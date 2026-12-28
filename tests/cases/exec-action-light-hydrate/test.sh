#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

"${HOLBUILD_POLY:-poly}" -q --error-exit --script "$SCRIPT_DIR/cone-write.sml"

# A worker checking a named target that resumes from a checkpoint installs
# no dependency before HOL: the checkpoint has them loaded.  It installs them
# once the theory passes, before its outputs, which are the ones a full
# install gives.  A script that loads a dependency the checkpoint lacks finds
# no file: the worker installs every dependency and builds the theory again.
# A project that reads dependency files itself, or a target the build didn't
# name, has them installed before HOL starts.

tmpdir=$(make_temp_dir)
server_pid=""
preload_pid=""
replace_pid=""
writer_pid=""
legacy_pid=""
fill_pid=""
cleanup() {
  if [[ -f "$tmpdir/control/download-enable" ]]; then touch "$tmpdir/control/download-release"; fi
  if [[ -d "$tmpdir/preload.pause" ]]; then touch "$tmpdir/preload.pause/release"; fi
  if [[ -d "$tmpdir/cone.pause" ]]; then touch "$tmpdir/cone.pause/release"; fi
  cleanup_pids KILL "$replace_pid" "$fill_pid"
  cleanup_pids TERM "$writer_pid" "$preload_pid" "$server_pid" "$legacy_pid"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT
use_case_cache "$tmpdir/cache"

# The worker reads a child's log a chunk at a time, keeping each chunk's
# tail: a missing file mid-line at the tail's first byte starts no line.
cat > "$tmpdir/scan.sml" <<'SML'
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
val log = valOf (OS.Process.getEnv "SCAN_LOG");
fun check (before_message, expected) =
  let
    val out = TextIO.openOut log
    val message = "Cannot find file CTheory.ui\n"
  in
    TextIO.output (out, CharVector.tabulate (1048576 - 4096 - 1, fn _ => #"x"));
    TextIO.output (out, before_message ^ message ^ CharVector.tabulate (8192, fn _ => #"y"));
    TextIO.closeOut out;
    if HolbuildBuildExecWorkerDiagnostics.log_names_missing_file (fn name => name = "CTheory.ui") log = expected then ()
    else (TextIO.output (TextIO.stdErr, "wrong answer after " ^ String.toString before_message ^ "\n");
          OS.Process.exit OS.Process.failure)
  end;
val _ = List.app check [("x", false), ("\n", true)];
val _ = OS.Process.exit OS.Process.success;
SML
SCAN_LOG=$tmpdir/scan.log "${HOLBUILD_POLY:-poly}" --script "$tmpdir/scan.sml" > "$tmpdir/scan.out" 2>&1 || {
  cat "$tmpdir/scan.out" >&2
  exit 1
}

project=$tmpdir/project
mkdir -p "$project/src"
write_toml() {
  cat > "$project/holproject.toml" <<TOML
$(write_schema2_prelude)
[project]
name = "light"

[build]
members = ["src"]
${1:-}

[actions.TTheory]
deps = ["CTheory"]
TOML
}
write_toml

write_action_theorem "$project" C bool c 'ACCEPT_TAC TRUTH'
# A differs each time it is built.
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors bool

val _ = save_thm ("a" ^ LargeInt.toString (Time.toMicroseconds (Time.now ())), TRUTH);
SML

# write_t STEP [AFTER [BEFORE]]: theory T, on A, whose second theorem's last
# step is STEP. BEFORE and AFTER surround the theorems. T's preload skips C.
write_t() {
  cat > "$project/src/TScript.sml" <<SML
Theory T
Ancestors A
${3:-}

Theorem t1:
  T
Proof
  ACCEPT_TAC TRUTH
QED

Theorem t2:
  T /\\ T
Proof
  CONJ_TAC >- ACCEPT_TAC TRUTH >> $1
QED
${2:-}
SML
}
# After the theorem a check resumes at: a load of C, by its path from the
# script's directory in the worker's stage, which the analyser doesn't see,
# and a theorem whose proof is $1.
load_c() {
  printf '\nval _ = load ("../../../obj/src/C" ^ "Theory");\n\nTheorem t3:\n  T\nProof\n  %s\nQED\n' "$1"
}

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$tmpdir/control"
url=$remote_url
worker_cache=$tmpdir/worker
# worker NAME [keep|fresh] [unnamed]: runs T's action on a fresh worker cache
# (the last one with keep), exported with T named as the build's target
# (with unnamed, none: every root theory is one).
worker() {
  export_spec "$1" "${3:-}"
  run_spec "$1" "${2:-}"
}
export_spec() {
  local name=$1 targets=(TTheory)
  [[ $2 == unnamed ]] && targets=()
  shift 2
  remote_url=$url exec_action_client action-spec --upload "$@" "${targets[@]}" \
    > "$tmpdir/$name.batch"
  spec=$(action_field "$tmpdir/$name.batch" light:TTheory 4)
  remote_key=$(action_field "$tmpdir/$name.batch" light:TTheory 3)
  [[ -n "$spec" ]] || { cat "$tmpdir/$name.batch" >&2; exit 1; }
}
# run_spec NAME [keep]: runs the last worker's spec again, on a fresh worker
# cache (the last one with keep).
run_spec() {
  local name=$1
  if [[ ${2:-} != keep ]]; then
    rm -rf "$worker_cache"
    link_hol_toolchain_cache "$worker_cache"
  fi
  : > "$request_log"
  remote_url=$url run_exec_action_worker "$name" "$worker_cache" "$spec" "$PWD" --share-heaps --answer-before-upload \
    --cone-records
}
# hydrated NAME LIGHT INSTALLED: the worker's hydrate left LIGHT dependencies
# uninstalled (full: it installed every one first), and installed INSTALLED.
hydrated() {
  if [[ $2 == full ]]; then
    ! exec_action_phases "$1" | grep -q "^hydlightn:" || {
      echo "worker $1 left dependencies uninstalled:" >&2; cat "$tmpdir/$1.result" >&2; exit 1; }
  else
    exec_action_phases "$1" | grep -qx "hydlightn:$2" || {
      echo "worker $1 left not $2 dependencies uninstalled:" >&2; cat "$tmpdir/$1.result" >&2; exit 1; }
  fi
  if [[ $3 == 0 ]]; then
    ! exec_action_phases "$1" | grep -q "^hydinstn:[1-9]" || {
      echo "worker $1 installed a dependency:" >&2; cat "$tmpdir/$1.result" "$tmpdir/$1.log" >&2; exit 1; }
  else
    exec_action_phases "$1" | grep -qx "hydinstn:$3" || {
      echo "worker $1 installed not $3 dependencies:" >&2; cat "$tmpdir/$1.result" >&2; exit 1; }
  fi
}
reran() {
  exec_action_phases "$1" | grep -qx "lightrerun:1" || {
    echo "worker $1 did not build again on every dependency:" >&2; cat "$tmpdir/$1.result" "$tmpdir/$1.log" >&2; exit 1; }
}
# stayed_light NAME: the worker left dependencies uninstalled before HOL and
# didn't build again.
stayed_light() {
  exec_action_phases "$1" | grep -q "^hydlightn:[1-9]" || {
    echo "worker $1 installed every dependency before HOL:" >&2; cat "$tmpdir/$1.result" >&2; exit 1; }
  ! exec_action_phases "$1" | grep -q "^lightrerun:" || {
    echo "worker $1 built again on every dependency:" >&2; cat "$tmpdir/$1.result" "$tmpdir/$1.log" >&2; exit 1; }
}
outputs() {
  require_file "$tmpdir/remote/ac/$remote_key"
  cp "$tmpdir/remote/ac/$remote_key" "$tmpdir/$1.entry"
}
forget_t() { rm -f "$tmpdir/remote/ac/$remote_key"; }
report() {
  local log
  log=$(result_log_hash "$tmpdir/$1.result")
  require_file "$tmpdir/remote/cas/$log"
  grep -v '^holbuild hol-phases ' "$tmpdir/remote/cas/$log"
}
asks_dependencies_first() { grep -rqx "option install-dependencies-first=true" "$tmpdir/remote"; }

# A and C are in the remote cache, as a batch's client leaves them.
write_t 'FAIL_TAC "first failure"'
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$url" build --force-theory ATheory CTheory) \
  > "$tmpdir/publish.log" 2>&1 || { cat "$tmpdir/publish.log" >&2; exit 1; }
c_key=$(cd "$project" && "$HOLBUILD_BIN" build --dry-run CTheory | awk '/input_key:/ {print $2; exit}')
c_remote=$(exec_action_cache_key "$c_key")
c_manifest_read_once() {
  [[ $(awk -v path="/ac/$c_remote" '$1 == "GET" && $2 == path { n++ } END { print n+0 }' "$request_log") == 1 ]] ||
    { echo "$1 fetched C's manifest more than once or missed it" >&2; cat "$request_log" >&2; exit 1; }
  require_file "$worker_cache/actions/$c_key/manifest"
}

# A full-install prefix must retain the script's names while still reporting
# a caught quiet load on a light resume.
cp -a "$tmpdir/remote" "$tmpdir/before-qload"
for meta in extended replaced; do
  if [[ $meta == extended ]]; then
    meta_open='open Meta'
    quiet_loader=qload
  else
    meta_open=''
    quiet_loader=saved_qload
  fi
  prefix=$(cat <<SML
val saved_qload = Meta.qload;
structure Meta = struct $meta_open val project_fact = TRUTH end;
fun load (n : int) = n + 1;
SML
)
  write_toml "install_dependencies_first = true"
  write_t 'ALL_TAC >> ALL_TAC >> FAIL_TAC "save a prefix"' '' "$prefix"
  worker "$meta-full-prefix"
  expect_exec_action "$meta-full-prefix" 1 "status=failed" "failure=proof"
  hydrated "$meta-full-prefix" full 2
  write_toml
  write_t 'ALL_TAC >> ALL_TAC >> ACCEPT_TAC (if load 41 = 42 then Meta.project_fact else raise Fail "wrong load")' \
    "$(printf '\nval c_loaded = (%s ("../../../obj/src/C" ^ "Theory"); true) handle _ => false;\n%s\n' \
      "$quiet_loader" 'val _ = save_thm (if c_loaded then "c_loaded" else "c_missing", TRUTH);')" "$prefix"
  worker "$meta-resumed"
  expect_exec_action "$meta-resumed" 0 "status=built"
  require_grep 'from: failed-prefix checkpoint' "$tmpdir/$meta-resumed.log"
  reran "$meta-resumed"
  rm -rf "$tmpdir/remote"/*
  cp -a "$tmpdir/before-qload"/. "$tmpdir/remote"/
done

# A failing target, with no checkpoint to resume from, starts from a fresh
# preload: its dependencies are installed first.  It shares its prefix.
write_t 'FAIL_TAC "first failure"'
worker first
expect_exec_action first 1 "status=failed" "failure=proof"
asks_dependencies_first && { echo "a named target's spec asks for the dependencies first" >&2; exit 1; }
hydrated first 2 2
c_manifest_read_once first

# Keep the obsolete C fixture for a separate check below.
sed 's/^blob sml /blob sml-template /' "$worker_cache/actions/$c_key/manifest" > "$tmpdir/retired-c"
require_grep '^blob sml-template ' "$tmpdir/retired-c"

# Pause one dependency's data fetch while the other entry completes.
a_key=$(cd "$project" && "$HOLBUILD_BIN" build --dry-run ATheory | awk '/input_key:/ {print $2; exit}')
mapfile -t fill_keys < <(printf '%s\n' "$a_key" "$c_key" | LC_ALL=C sort)
first_key=${fill_keys[0]}
second_key=${fill_keys[1]}
first_remote=$(exec_action_cache_key "$first_key")
for key in "${fill_keys[@]}"; do
  cp "$worker_cache/actions/$key/manifest" "$tmpdir/$key.manifest"
done
second_dat=$(awk '$1 == "blob" && $2 == "dat" { print $3 }' "$tmpdir/$second_key.manifest")
[[ -n $second_dat ]]
cp "$tmpdir/remote/ac/$first_remote" "$tmpdir/first-remote"
python3 - "$tmpdir/first-remote" "$tmpdir/changed-remote" <<'PY'
from hashlib import sha256
from pathlib import Path
import sys

header, manifest = Path(sys.argv[1]).read_bytes().split(b"manifest-text-v1\n", 1)
changed = b"".join(line for line in manifest.splitlines(keepends=True) if not line.startswith(b"proof-timeout="))
changed += b"proof-timeout=9876\n"
metadata = [line for line in header.splitlines() if not line.startswith((b"manifest-size ", b"manifest-sha256 "))]
metadata += [f"manifest-size {len(changed)}".encode(), b"manifest-sha256 " + sha256(changed).hexdigest().encode()]
Path(sys.argv[2]).write_bytes(b"\n".join(metadata) + b"\nmanifest-text-v1\n" + changed)
PY

pause_download() {
  : > "$request_log"
  rm -f "$tmpdir/control/download-event" "$tmpdir/control/download-release"
  printf '%s\n' "$2" > "$tmpdir/control/download-key"
  touch "$tmpdir/control/download-enable"
  HOLBUILD_CACHE=$worker_cache "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$url" exec-action "$spec" \
    --share-heaps --answer-before-upload --cache-limit-gb 1000 --cone-records \
    --result "$tmpdir/$1.result" > "$tmpdir/$1.log" 2>&1 &
  fill_pid=$!
  wait_for_exec_action_marker "$tmpdir/control/download-event" "$fill_pid" ||
    { cat "$tmpdir/$1.log" >&2; exit 1; }
}
pause_fill() {
  write_t "ALL_TAC >> FAIL_TAC \"$1\""
  HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0 export_spec "$1" ""
  if [[ -f "$tmpdir/changed-remote" ]]; then
    mv "$tmpdir/changed-remote" "$tmpdir/control/ac-then-$first_remote"
  fi
  pause_download "$1" "$second_dat"
  require_file "$tmpdir/$1.result"
  exec_action_phases "$1" | grep -qx "conewhints:1"
  [[ ! -e "$worker_cache/actions/$second_key/manifest" ]]
}
finish_fill() {
  touch "$tmpdir/control/download-release"
  worker_status=0
  wait "$fill_pid" || worker_status=$?
  fill_pid=""
  rm "$tmpdir/control/download-enable"
  expect_exec_action "$1" 1 "status=failed" "failure=proof"
}
install_test_entry() {
  local cache=$1 key=$2 manifest=$3 hash
  local entry=$1/actions/$2
  mkdir -p "$entry" "$cache/blobs"
  while read -r hash; do
    [[ -f "$cache/blobs/$hash" ]] ||
      cp "$tmpdir/remote/cas/$hash" "$cache/blobs/$hash"
  done < <(awk '$1 == "blob" { print $3 }' "$manifest")
  cp "$manifest" "$entry/staged"
  mv "$entry/"{staged,manifest}
}

# Reuse the exported action with extra cached dependencies so the signature
# downloads can saturate either install width without building more theories.
write_t 'ALL_TAC >> FAIL_TAC "after mixed full install"'
HOLBUILD_TEST_DEPS_BUNDLE_BYTES=1000000000 export_spec mixed-full unnamed
python3 "$SCRIPT_DIR/install-fixture.py" "$tmpdir" "$spec" "$c_key"
source_hash=$(awk '$1 == "source" { print $4 }' "$tmpdir/remote/cas/$spec")
c_sig=$(awk '$1 == "blob" && $2 == "sig" { print $3 }' "$tmpdir/$c_key.manifest")
for key in "${fill_keys[@]}"; do
  install_test_entry "$tmpdir/install-cache" "$key" "$tmpdir/$key.manifest"
done
printf 'holbuild-cache-members-v1\n%s\n' "$url" > "$tmpdir/remote/membership"
mkdir "$tmpdir/remote/mirror"
ln -s ../cas "$tmpdir/remote/mirror/cas"
ln -s ../ac "$tmpdir/remote/mirror/ac"
printf 'silent\n' > "$tmpdir/curl-command.cfg"

check_install_width() {
  local name=$1 endpoint=$2 width=$3 spec_file=$tmpdir/install-width.spec
  local digest
  digest=$(sha256sum < "$spec_file" | cut -d' ' -f1)
  worker_cache=$tmpdir/worker-$name
  link_hol_toolchain_cache "$worker_cache"
  cp -R "$tmpdir/install-cache/." "$worker_cache/"
  printf 'corrupt signature\n' > "$worker_cache/blobs/$c_sig"
  : > "$request_log"
  rm -f "$tmpdir/control/"download-{key,release}
  touch "$tmpdir/control/download-enable"
  HOLBUILD_CACHE=$worker_cache "$HOLBUILD_BIN" --remote-cache "$endpoint" exec-action "$digest" \
    --spec-file "$spec_file" --blob-file "$tmpdir/remote/cas/$source_hash" \
    --cache-limit-gb 1000 --result "$tmpdir/$name.result" > "$tmpdir/$name.log" 2>&1 &
  fill_pid=$!
  wait_for_log_count '^GET .*/cas/' "$request_log" "$width" 15 "$fill_pid"
  # The held downloads occupy all slots before C's remote restore can start.
  # Its fully local peer finished, and C's valid data was never placed.
  find "$worker_cache" -name ATheory.sig -print -quit | grep -q .
  if [[ -n $(find "$worker_cache" -name 'CTheory.*' -print -quit) ]]; then
    echo "$name placed part of C before fetching its corrupt signature" >&2
    exit 1
  fi
  if [[ -f "$worker_cache/action-resident" ]]; then
    require_no_grep "$c_key" "$worker_cache/action-resident"
  fi
  finish_fill "$name"
  require_grep 'after mixed full install' "$tmpdir/$name.log"
  hydrated "$name" full 19
  if [[ $(exec_action_phase_ms "$name" cacheinstallpeak) != "$width" ||
        $(exec_action_phase_ms "$name" cacheinstallblobokn) != 18 ]]; then
    echo "$name expected a peak of $width and 18 signature downloads" >&2
    cat "$tmpdir/$name.result" >&2
    exit 1
  fi
  cmp "$tmpdir/remote/cas/$c_sig" "$worker_cache/blobs/$c_sig"
  require_grep "$c_key" "$worker_cache/action-resident"
}
check_install_width fixed-install "$url" 16
require_no_grep 'using the curl command' "$tmpdir/fixed-install.log"
check_install_width ring-install "$url,$url/mirror" 4
HOLBUILD_REMOTE_CACHE_DISCOVERY_URL=$url/membership check_install_width discovery-install "$url" 4
require_grep '^GET /membership$' "$request_log"
HOLBUILD_REMOTE_CACHE_CURL_CONFIG=$tmpdir/curl-command.cfg check_install_width curl-install "$url" 4
require_grep 'using the curl command' "$tmpdir/curl-install.log"

# A local data-header failure is collected before a remote miss. Keep their
# original order in the receipt, including when the first dependency misses remotely.
worker_cache=$tmpdir/worker-missing-order
link_hol_toolchain_cache "$worker_cache"
cp -R "$tmpdir/install-cache/." "$worker_cache/"
missing_spec=$tmpdir/install-missing.spec
missing_digest=$(sha256sum < "$missing_spec" | cut -d' ' -f1)
run_exec_action_worker install-missing "$worker_cache" "$missing_digest" "$PWD" \
  --spec-file "$missing_spec" --blob-file "$tmpdir/remote/cas/$source_hash"
expect_exec_action install-missing 3 'status=failed' 'failure=input-missing'
diff -u "$tmpdir/install-missing.expected" <(sed -n '/^missing=/p; /^missing-more=/p' "$tmpdir/install-missing.result")
worker_cache=$tmpdir/worker

rm -rf "$worker_cache"
link_hol_toolchain_cache "$worker_cache"
pause_fill fill-interrupted
wait_for_exec_action_marker "$worker_cache/actions/$first_key/manifest" "$fill_pid"
cmp "$tmpdir/$first_key.manifest" "$worker_cache/actions/$first_key/manifest"
[[ $(awk -v path="/ac/$first_remote" '$1 == "GET" && $2 == path { n++ } END { print n+0 }' "$request_log") == 1 ]]
python3 - "$worker_cache" <<'PY'
import fcntl
from pathlib import Path
import sys

cache = Path(sys.argv[1])
for name in ("action.lock", "post-result.lock"):
    with (cache / name).open("r+") as lock:
        fcntl.lockf(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
PY
kill -TERM "$fill_pid"
finish_fill fill-interrupted
require_grep "cone fill .*status=cancelled .*installed=1 " "$tmpdir/fill-interrupted.log"
cmp "$tmpdir/$first_key.manifest" "$worker_cache/actions/$first_key/manifest"
while read -r hash; do
  require_file "$worker_cache/blobs/$hash"
done < <(awk '$1 == "blob" { print $3 }' "$tmpdir/$first_key.manifest")
[[ ! -e "$worker_cache/actions/$second_key/manifest" ]]
mv "$tmpdir/first-remote" "$tmpdir/remote/ac/$first_remote"

# A verified blob can survive cancellation without a manifest. Evict it to
# force another transfer. Failure to fetch the hinted blob must not read a
# fresh manifest.
rm -f "$worker_cache/blobs/$second_dat"
mv "$tmpdir/remote/cas/$second_dat" "$tmpdir/lost-dat"
write_t 'ALL_TAC >> FAIL_TAC "fill-missing-blob"'
HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0 worker fill-missing-blob keep
expect_exec_action fill-missing-blob 1 "status=failed" "failure=proof"
require_grep "cone fill .*status=done .*installed=0 skipped=0 failed=1 " "$tmpdir/fill-missing-blob.log"
second_remote=$(exec_action_cache_key "$second_key")
[[ $(awk -v path="/ac/$second_remote" '$1 == "GET" && $2 == path { n++ } END { print n+0 }' "$request_log") == 1 ]]
[[ ! -e "$worker_cache/actions/$second_key/manifest" ]]
mv "$tmpdir/lost-dat" "$tmpdir/remote/cas/$second_dat"

# A complete resident can win after the fill has begun transferring its blobs.
pause_fill fill-race
sed '/^proof-timeout=/d' "$tmpdir/$second_key.manifest" > "$tmpdir/racer"
printf 'proof-timeout=0.001\n' >> "$tmpdir/racer"
install_test_entry "$worker_cache" "$second_key" "$tmpdir/racer"
finish_fill fill-race
cmp "$tmpdir/racer" "$worker_cache/actions/$second_key/manifest"
require_grep "cone fill .*status=done .*installed=0 skipped=1 failed=0 " "$tmpdir/fill-race.log"
for phase in write hit; do
  write_t "ALL_TAC >> FAIL_TAC \"fill-$phase\""
  HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0 worker "fill-$phase" keep
  expect_exec_action "fill-$phase" 1 "status=failed" "failure=proof"
  exec_action_phases "fill-$phase" | grep -qx "cone$phase:1"
done
hydrated fill-write 2 0
exec_action_phases fill-write | grep -qx 'cachewalkbloblocaln:2'
require_no_grep '^phase-ms=.*cachewalkpeak:' "$tmpdir/fill-write.result"

# If a nonportable remote read loses to a valid local publication, the
# successful retry contributes no hint and the cone can be written.
rm -rf "$worker_cache"
link_hol_toolchain_cache "$worker_cache"
install_test_entry "$worker_cache" "$second_key" "$tmpdir/$second_key.manifest"
nonportable=$tmpdir/nonportable
install_test_entry "$nonportable" "$first_key" "$tmpdir/$first_key.manifest"
python3 "$HOLBUILD_ROOT/tests/fixtures/rewrite_cached_dat_load.py" \
  "$nonportable" "$first_key" '"/former-checkout/Theory.dat"'
bad_sml=$(awk '$1 == "blob" && $2 == "sml" { print $3 }' "$nonportable/actions/$first_key/manifest")
write_t 'ALL_TAC >> FAIL_TAC "fill-rejected-hint"'
HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0 export_spec fill-rejected-hint ""
python3 "$HOLBUILD_ROOT/tests/fixtures/remote_cache_entry.py" "$nonportable" "$first_key" \
  "$tmpdir/remote/cas" "$tmpdir/control/ac-stale-$first_remote"
pause_download fill-rejected-hint "$bad_sml"
install_test_entry "$worker_cache" "$first_key" "$tmpdir/$first_key.manifest"
finish_fill fill-rejected-hint
exec_action_phases fill-rejected-hint | grep -qx "conewrite:1"
rm -f "$tmpdir/control/ac-stale-$first_remote"

# A store outage leaves an existing resident and the verdict intact.
rm -rf "$worker_cache"
link_hol_toolchain_cache "$worker_cache"
install_test_entry "$worker_cache" "$second_key" "$tmpdir/$second_key.manifest"
first_dat=$(awk '$1 == "blob" && $2 == "dat" { print $3 }' "$tmpdir/$first_key.manifest")
printf '503\n' > "$tmpdir/control/cas-get-status-$first_dat"
write_t 'ALL_TAC >> FAIL_TAC "fill-unavailable"'
HOLBUILD_TEST_CACHE_RETRY_DELAYS= HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0 worker fill-unavailable keep
expect_exec_action fill-unavailable 1 "status=failed" "failure=proof"
require_grep "cone fill .*status=unavailable " "$tmpdir/fill-unavailable.log"
require_no_file "$worker_cache/actions/$first_key/manifest"
cmp "$tmpdir/$second_key.manifest" "$worker_cache/actions/$second_key/manifest"
rm "$tmpdir/control/cas-get-status-$first_dat"

write_t 'ALL_TAC >> FAIL_TAC "fill-disk"'
HOLBUILD_TEST_DISK_FLOOR="999999999999999999 0" HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0 worker fill-disk
expect_exec_action fill-disk 3 "status=failed" "failure=disk"
exec_action_phases fill-disk | grep -qx "conewhints:1"
if grep -q "exec-action cone fill" "$tmpdir/fill-disk.log"; then
  echo "worker started a cone fill after reporting a disk failure" >&2
  exit 1
fi
require_no_file "$worker_cache/locks/cone-fill.lock"
require_no_file "$worker_cache/actions/$first_key/manifest"

write_t 'ALL_TAC >> ACCEPT_TAC TRUTH' '(* fill-disk-floor *)'
HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0 export_spec fill-disk-floor "" --check-only
HOLBUILD_TEST_DISK_FLOOR="999999999999999999 0" run_spec fill-disk-floor
expect_exec_action fill-disk-floor 0 "status=built"
exec_action_phases fill-disk-floor | grep -qx "conewhints:1"
require_grep "cone fill .*status=disk-full .*installed=0 " "$tmpdir/fill-disk-floor.log"
require_no_file "$worker_cache/locks/cone-fill.lock"
require_no_file "$worker_cache/actions/$first_key/manifest"

# Light hydration drops a retired local entry. The fill uses its validated replacement.
rm -rf "$worker_cache"
link_hol_toolchain_cache "$worker_cache"
mkdir -p "$worker_cache/actions/$c_key"
mv "$tmpdir/retired-c" "$worker_cache/actions/$c_key/manifest"
write_t 'ALL_TAC >> FAIL_TAC "resumed failure"'
HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0 worker resume-fail keep
expect_exec_action resume-fail 1 "status=failed" "failure=proof"
require_grep "resumed failure" "$tmpdir/resume-fail.log"
hydrated resume-fail 2 0
exec_action_phases resume-fail | grep -qx 'cachewalkmanifestokn:2'
exec_action_phases resume-fail | grep -qx 'cachewalkblobokbytes:[1-9][0-9]*'
exec_action_phases resume-fail | grep -qx 'cachewalkpeak:[12]'
exec_action_phases resume-fail | grep -qx "conewhints:1"
exec_action_phases resume-fail | grep -qx "conewhintn:2"
cmp "$tmpdir/$c_key.manifest" "$worker_cache/actions/$c_key/manifest"
resume_log="$tmpdir/remote/cas/$(result_log_hash "$tmpdir/resume-fail.result")"
grep -Eq $'^holbuild: cone hints\t[0-9a-f]{64}\t2\t0\t(mt|tm)$' "$resume_log"

write_t 'ALL_TAC >> (fn g => (load ("../../../obj/src/C" ^ "Theory"); FAIL_TAC "after preload rerun" g))'
export_spec preload-rerun "" --no-checkpoint-saves
mkdir "$tmpdir/preload.pause"
printf 'MemTotal: 67108864 kB\nMemAvailable: 67108864 kB\n' > "$tmpdir/preload-meminfo"
HOLBUILD_TEST_BUILD_PAUSE=$tmpdir/preload.pause HOLBUILD_CACHE=$worker_cache \
  HOLBUILD_COOPERATE_DIR=$tmpdir/preload-coop HOLBUILD_TEST_MEMINFO=$tmpdir/preload-meminfo HOLBUILD_TEST_CGROUP= \
  "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --machine-max-mem 3072 --remote-cache "$url" exec-action "$spec" \
  --share-heaps --last-host --answer-before-upload --cache-limit-gb 1000 \
  --result "$tmpdir/preload-rerun.result" > "$tmpdir/preload-rerun.log" 2>&1 &
preload_pid=$!
for _ in $(seq 1 1000); do
  [[ -e "$tmpdir/preload.pause/reached" ]] && compgen -G "$worker_cache/checkpoints/.holbuild-preload.*.loaded" >/dev/null && break
  sleep 0.01
done
require_file "$tmpdir/preload.pause/reached"
compgen -G "$worker_cache/checkpoints/.holbuild-preload.*.loaded" >/dev/null
leases=("$tmpdir/preload-coop"/lease-*)
[[ ${#leases[@]} == 1 && -f "${leases[0]}" ]]
touch "$tmpdir/preload.pause/release"
for _ in $(seq 1 1000); do
  [[ -s "$tmpdir/preload-rerun.result" ]] && break
  sleep 0.01
done
require_file "$tmpdir/preload-rerun.result"
worker_status=0
wait "$preload_pid" || worker_status=$?
preload_pid=""
expect_exec_action preload-rerun 1 "status=failed" "failure=proof"
reran preload-rerun
exec_action_phases preload-rerun | grep -qx 'preloaded:1'
require_grep 'after preload rerun' "$tmpdir/preload-rerun.log"
require_no_file "${leases[0]}"

# A passing one installs its dependencies after HOL, and publishes the
# outputs a full install gives.
write_t "ALL_TAC >> ACCEPT_TAC TRUTH"
worker resume-pass
expect_exec_action resume-pass 0 "status=built"
require_grep "from: failed-prefix checkpoint in t2" "$tmpdir/resume-pass.log"
hydrated resume-pass 2 2
exec_action_phases resume-pass | grep -qx 'cacheinstallblobokn:[1-9][0-9]*'
c_manifest_read_once resume-pass
outputs resume-pass

# Exercise the fill's public interface against actual theory entries.
start_direct_fill() {
  local name=$1 budget=$2
  shift 2
  FILL_KEYS="$*" FILL_CACHE="$tmpdir/$name-cache" FILL_REMOTE="$url" FILL_BUDGET="$budget" \
    HOLBUILD_CACHE_TRACE=1 HOLBUILD_TEST_CACHE_RETRY_DELAYS=${HOLBUILD_TEST_CACHE_RETRY_DELAYS:-} \
    "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$SCRIPT_DIR/cone-fill.sml" \
    > "$tmpdir/$name.log" 2>&1 &
  fill_pid=$!
}
gate_blob() {
  rm -f "$tmpdir/control/download-gate-$1-release"
  touch "$tmpdir/control/download-gate-$1-enable"
}
wait_blob() { wait_for_exec_action_marker "$tmpdir/control/download-gate-$1-event" "$fill_pid"; }
release_blob() {
  touch "$tmpdir/control/download-gate-$1-release"
  rm "$tmpdir/control/download-gate-$1-enable" "$tmpdir/control/download-gate-$1-event"
}
require_fill_times() {
  require_grep 'thread_fetch_ms=[0-9][0-9]* thread_lock_ms=[0-9][0-9]* thread_publish_ms=[0-9][0-9]*' "$tmpdir/$1.log"
}

# The held GET must time out in a forked transfer worker.
gate_blob "$second_dat"
start_direct_fill fill-thread-deadline 5 "$first_key" "$second_key"
wait_blob "$second_dat"
wait "$fill_pid"
fill_pid=""
release_blob "$second_dat"
require_grep 'cone fill .*status=deadline .*failed=0 ' "$tmpdir/fill-thread-deadline.log"
require_no_file "$tmpdir/fill-thread-deadline-cache/actions/$second_key/manifest"
require_fill_times fill-thread-deadline

# Both gated workers are in flight when the third publishes. A 503 then
# stops the remaining worker before it can publish its manifest.
t_key=$(sed -n 's/^input_key=//p' "$tmpdir/resume-pass.entry")
second_sig=$(awk '$1 == "blob" && $2 == "sig" { print $3 }' "$tmpdir/$second_key.manifest")
start_gated_fill() {
  local name=$1
  gate_blob "$first_dat"
  gate_blob "$second_sig"
  start_direct_fill "$name" 40 "$first_key" "$second_key" "$t_key"
  wait_blob "$first_dat"
  wait_blob "$second_sig"
  wait_for_exec_action_marker "$tmpdir/$name-cache/actions/$t_key/manifest" "$fill_pid"
}
check_stopped_fill() {
  local name=$1
  wait "$fill_pid"
  fill_pid=""
  [[ $(wc -l < "$request_log") == "$requests_before_release" ]]
  rm "$tmpdir/control/cas-get-status-$first_dat"
  require_grep 'cone fill .*status=unavailable .*installed=1 skipped=0 failed=0 ' "$tmpdir/$name.log"
  cmp "$worker_cache/actions/$t_key/manifest" "$tmpdir/$name-cache/actions/$t_key/manifest"
  require_no_file "$tmpdir/$name-cache/actions/$first_key/manifest"
  require_no_file "$tmpdir/$name-cache/actions/$second_key/manifest"
  require_fill_times "$name"
}
start_gated_fill fill-parallel-unavailable
printf '503\n' > "$tmpdir/control/cas-get-status-$first_dat"
release_blob "$first_dat"
wait_for_log_count 'cone fill stopping reason=unavailable' "$tmpdir/fill-parallel-unavailable.log" 1 10 "$fill_pid"
requests_before_release=$(wc -l < "$request_log")
release_blob "$second_sig"
check_stopped_fill fill-parallel-unavailable

# The first worker exhausts its retry window while the second is waiting
# for its next attempt. The shared stop must prevent that later request.
second_sml=$(awk '$1 == "blob" && $2 == "sml" { print $3 }' "$tmpdir/$second_key.manifest")
gate_blob "$second_sml"
HOLBUILD_TEST_CACHE_RETRY_DELAYS=8,8 start_gated_fill fill-staggered-retry
printf '503\n' > "$tmpdir/control/cas-get-status-$first_dat"
release_blob "$first_dat"
wait_for_log_count "/cas/$first_dat .*retrying in 8 s" "$tmpdir/fill-staggered-retry.log" 1 10 "$fill_pid"
gate_blob "$first_dat"
wait_blob "$first_dat"
release_blob "$second_sig"
wait_blob "$second_sml"
printf '503\n' > "$tmpdir/control/cas-get-status-$second_sml"
release_blob "$second_sml"
wait_for_log_count "/cas/$second_sml .*retrying in 8 s" "$tmpdir/fill-staggered-retry.log" 1 10 "$fill_pid"
requests_before_release=$(wc -l < "$request_log")
release_blob "$first_dat"
wait_for_log_count 'cone fill .*status=unavailable ' "$tmpdir/fill-staggered-retry.log" 1 6 ""
check_stopped_fill fill-staggered-retry
rm "$tmpdir/control/cas-get-status-$second_sml"

# The curl command must also respect the stop, even with configured retries.
printf 'retry = 1\nretry-delay = 1\n' > "$tmpdir/fill-retry.curl"
HOLBUILD_REMOTE_CACHE_CURL_CONFIG="$tmpdir/fill-retry.curl" start_gated_fill fill-curl-retry
require_grep 'remote cache: using the curl command' "$tmpdir/fill-curl-retry.log"
printf '503\n' > "$tmpdir/control/cas-get-status-$first_dat"
release_blob "$first_dat"
wait_for_log_count 'cone fill stopping reason=unavailable' "$tmpdir/fill-curl-retry.log" 1 10 "$fill_pid"
requests_before_release=$(wc -l < "$request_log")
printf '503\n' > "$tmpdir/control/cas-get-status-$second_sig"
release_blob "$second_sig"
check_stopped_fill fill-curl-retry
rm "$tmpdir/control/cas-get-status-$second_sig"

# Run again on a fresh host, it restores its published entry, installs the
# dependencies and restores it again against them.
run_spec resume-cached
expect_exec_action resume-cached 0 "status=cached"
hydrated resume-cached 2 2
c_manifest_read_once resume-cached
if exec_action_phases resume-cached | grep -q '^hydcutofffull:'; then
  echo "worker recalculated the cutoff for unchanged dependency outputs" >&2
  exit 1
fi

# An unrecorded preload uses the full cutoff check even if its file is absent.
sed '/^action-text$/i load object .holbuild/obj/src/UnrecordedTheory' \
  "$tmpdir/remote/cas/$spec" > "$tmpdir/unrecorded.spec"
spec=$(sha256sum "$tmpdir/unrecorded.spec" | cut -d' ' -f1)
cp "$tmpdir/unrecorded.spec" "$tmpdir/remote/cas/$spec"
run_spec resume-unrecorded keep
expect_exec_action resume-unrecorded 0 "status=cached"
exec_action_phases resume-unrecorded | grep -q '^hydcutofffull:'

forget_t
write_toml "install_dependencies_first = true"
worker full-pass
expect_exec_action full-pass 0 "status=built"
asks_dependencies_first || { echo "no spec asks for the dependencies first" >&2; exit 1; }
hydrated full-pass full 2
outputs full-pass
cmp "$tmpdir/resume-pass.entry" "$tmpdir/full-pass.entry" ||
  { echo "the light and the full install published different entries" >&2; exit 1; }
write_toml

# A script that loads C, which the resumed checkpoint lacks, finds no file;
# the worker installs every dependency and builds T again, to the verdict
# and diagnostics a full install gives.
write_t "ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH" "$(load_c 'ACCEPT_TAC (DB.fetch "C" "c")')"
worker load-pass
expect_exec_action load-pass 0 "status=built"
reran load-pass
write_t 'ALL_TAC >> ALL_TAC >> ALL_TAC >>
  (fn g => (load ("../../../obj/src/C" ^ "Theory"); FAIL_TAC "after the load" g))'
# The full install below starts from the remote as this run finds it, and
# reports the same log, timings aside; the light run's missing file is in
# neither.
cp -a "$tmpdir/remote" "$tmpdir/remote.before"
worker load-fail
expect_exec_action load-fail 1 "status=failed" "failure=proof"
reran load-fail
require_grep "after the load" "$tmpdir/load-fail.log"
report load-fail > "$tmpdir/load-fail.report"
write_toml "install_dependencies_first = true"
rm -rf "$tmpdir/remote"/*
cp -a "$tmpdir/remote.before"/. "$tmpdir/remote"/
worker load-fail-full
expect_exec_action load-fail-full 1 "status=failed" "failure=proof"
require_grep "after the load" "$tmpdir/load-fail-full.log"
diff "$tmpdir/load-fail.report" <(report load-fail-full) ||
  { echo "the rerun and the full install reported different logs" >&2; exit 1; }
! grep -q "Cannot find file" "$tmpdir/load-fail.report" ||
  { echo "the rerun reported the light run's missing file" >&2; exit 1; }
# The full run saved a t2 prefix with C loaded by the tactic.
rm -rf "$tmpdir/remote"/*
cp -a "$tmpdir/remote.before"/. "$tmpdir/remote"/

# A script that catches the failed load and passes, exporting what it found,
# is caught by its log: the worker builds T again on every dependency, and
# publishes what a full install gives.
write_toml
write_t "ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH" "$(printf '\n%s\n%s\n' \
  'val c_loaded = (load ("../../../obj/src/C" ^ "Theory"); true) handle _ => false;' \
  'val _ = save_thm (if c_loaded then "c_loaded" else "c_missing", TRUTH);')"
worker load-catch
expect_exec_action load-catch 0 "status=built"
reran load-catch
outputs load-catch
forget_t
write_toml "install_dependencies_first = true"
worker load-catch-full
expect_exec_action load-catch-full 0 "status=built"
outputs load-catch-full
cmp "$tmpdir/load-catch.entry" "$tmpdir/load-catch-full.entry" ||
  { echo "the rerun and the full install published different entries" >&2; exit 1; }

# So does a quiet load, for which HOL writes nothing: uncaught, and caught.
write_toml
write_t "ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH" "$(printf '\n%s\n\nTheorem t3:\n  T\nProof\n  %s\nQED\n' \
  'val _ = qload ("../../../obj/src/C" ^ "Theory");' 'ACCEPT_TAC (DB.fetch "C" "c")')"
worker qload-pass
expect_exec_action qload-pass 0 "status=built"
reran qload-pass
write_t "ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH" "$(printf '\n%s\n%s\n' \
  'val c_loaded = (qload ("../../../obj/src/C" ^ "Theory"); true) handle _ => false;' \
  'val _ = save_thm (if c_loaded then "c_loaded" else "c_missing", TRUTH);')"
worker qload-catch
expect_exec_action qload-catch 0 "status=built"
reran qload-catch
write_toml "install_dependencies_first = true"

# A script that looks for C's file itself, which finds none on a light
# install and says nothing HOL would, passes when its project asks for the
# dependencies first.
write_t "ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH" "$(printf '\nTheorem t3:\n  T\nProof\n  %s\nQED\n' \
  '(if OS.FileSys.access ("../../../obj/src/C" ^ "Theory.ui", []) then ACCEPT_TAC TRUTH else FAIL_TAC "no C")')"
worker probe-full
expect_exec_action probe-full 0 "status=built"
hydrated probe-full full 2
write_toml

# A script that catches a failed load of a library no dependency has, by a
# name the analyser doesn't see, would find it missing on a full install
# too: the worker keeps its light run, passing or failing.
catch_other='val _ = (load ("noSuch" ^ "Lib"); ()) handle _ => ();'
write_t "ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH" "$(printf '\n%s\n' "$catch_other")"
worker other-catch
expect_exec_action other-catch 0 "status=built"
stayed_light other-catch
write_t "ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH" "$(printf '\n%s\n\nTheorem t3:\n  T\nProof\n  %s\nQED\n' \
  "$catch_other" 'FAIL_TAC "after the other load"')"
worker other-fail
expect_exec_action other-fail 1 "status=failed" "failure=proof"
require_grep "after the other load" "$tmpdir/other-fail.log"
stayed_light other-fail

# A target the build didn't name, as every root theory is one when it names
# none, has its dependencies installed first.
write_t "ALL_TAC >> ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH"
worker unnamed fresh unnamed
expect_exec_action unnamed 0 "status=built"
hydrated unnamed full 2

# A kept copy of A whose entry the remote has since replaced, as when A was
# built again: a failing check resumes from the checkpoint the copy's records
# give, and reports its verdict; a passing one finds the install differs from
# those records, an internal failure, which the retry, on the remote's copy,
# passes.  A failing one resumes so on a host that may decline the
# checkpoint's short deps heap too: its failed prefix on that heap keeps
# the heap, with nothing installed to weigh a decline.
write_t "ALL_TAC >> ALL_TAC >> ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH"
worker kept-pass
expect_exec_action kept-pass 0 "status=built"
a_key=$(cd "$project" && "$HOLBUILD_BIN" build --dry-run ATheory | awk '/input_key:/ {print $2; exit}')
a_entry=$tmpdir/remote/ac/$(exec_action_cache_key "$a_key")
require_file "$a_entry"
cp "$a_entry" "$tmpdir/a-before"
# The client's own cache keeps A's first outputs, which a rebuild publishes
# again: drop it too.
rm -r "$a_entry" "$tmpdir/cache/actions/$a_key"
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$url" build --force-theory ATheory) \
  > "$tmpdir/republish.log" 2>&1 || { cat "$tmpdir/republish.log" >&2; exit 1; }
# Each check below starts from this host, with its stale copy of A.
cp -a "$worker_cache" "$tmpdir/worker.kept"
restore_kept() { rm -rf "$worker_cache"; cp -a "$tmpdir/worker.kept" "$worker_cache"; }
# A host whose module store holds none can decline no heap.
rm -rf "$worker_cache/theory-modules"
write_t 'ALL_TAC >> FAIL_TAC "kept failure"'
worker kept-fail keep
expect_exec_action kept-fail 1 "status=failed" "failure=proof"
require_grep "kept failure" "$tmpdir/kept-fail.log"
hydrated kept-fail 0 0
if [[ ${HOLBUILD_TEST_REQUIRE_THEORY_MODULES:-0} == 1 ]]; then
  # The earlier checks stored modules, and the heap the first one published
  # loads none.
  restore_kept
  find "$worker_cache/theory-modules" -mindepth 2 -maxdepth 2 -type f -name '[0-9a-fA-F]*-*' | grep -q . ||
    { echo "the host stored no theory module" >&2; exit 1; }
  run_spec kept-short keep
  expect_exec_action kept-short 1 "status=failed" "failure=proof"
  require_grep "kept failure" "$tmpdir/kept-short.log"
  hydrated kept-short 0 0
  exec_action_phases kept-short | grep -qx 'resfpn:1' ||
    { echo "kept-short didn't resume from its failed prefix:" >&2; cat "$tmpdir/kept-short.result" >&2; exit 1; }
fi
restore_kept
write_t "ALL_TAC >> ALL_TAC >> ALL_TAC >> ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH"
worker kept-stale keep
expect_exec_action kept-stale 3 "status=failed" "failure=internal"
cat "$tmpdir/kept-stale.result" "$tmpdir/kept-stale.log" > "$tmpdir/kept-stale.both"
require_grep "the dependencies installed differ from the records the build started from" "$tmpdir/kept-stale.both"
worker kept-retry keep
expect_exec_action kept-retry 0 "status=built"

# A direct dependency changed on the remote after the light pass read it.
write_t "ALL_TAC >> ALL_TAC >> ALL_TAC >> ALL_TAC >> ALL_TAC >> ALL_TAC >> ACCEPT_TAC TRUTH"
HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0 export_spec remote-changed ""
cp "$a_entry" "$tmpdir/control/ac-then-${a_entry##*/}"
cp "$tmpdir/a-before" "$a_entry"
run_spec remote-changed
expect_exec_action remote-changed 3 "status=failed" "failure=internal"
require_grep "the dependencies installed differ from the records the build started from" "$tmpdir/remote-changed.log"
exec_action_phases remote-changed | grep -qx "conewhints:1"
if grep -q 'exec-action cone fill' "$tmpdir/remote-changed.log"; then
  echo "worker filled from the light walk after switching to a full install" >&2
  cat "$tmpdir/remote-changed.log" >&2
  exit 1
fi
run_spec remote-changed-retry keep
expect_exec_action remote-changed-retry 0 "status=built"

# A light check leaves what an earlier action installed in the worker's
# root, though its spec doesn't name it: a failing one never prunes the root;
# a passing one prunes it as it installs.  Here T drops C, which the host
# holds from the checks above.
cp -a "$worker_cache" "$tmpdir/worker.with-c"
write_toml
sed -i '/^\[actions\.TTheory\]/,$d' "$project/holproject.toml"
write_t 'FAIL_TAC "without C"'
worker drop-c-first
expect_exec_action drop-c-first 1 "status=failed" "failure=proof"
c_files() { find "$worker_cache" -path '*/obj/src/CTheory.dat' | grep -q .; }
rm -rf "$worker_cache"
cp -a "$tmpdir/worker.with-c" "$worker_cache"
c_files || { echo "the host holds no copy of C" >&2; exit 1; }
# Nor may it decline the heap, which would install first.
rm -rf "$worker_cache/theory-modules"
write_t 'ALL_TAC >> FAIL_TAC "resumed without C"'
worker drop-c-fail keep
expect_exec_action drop-c-fail 1 "status=failed" "failure=proof"
require_grep "resumed without C" "$tmpdir/drop-c-fail.log"
! exec_action_phases drop-c-fail | grep -q "^hydprune" ||
  { echo "a failing light check pruned the root" >&2; cat "$tmpdir/drop-c-fail.result" >&2; exit 1; }
c_files || { echo "a failing light check removed C" >&2; exit 1; }
write_t "ALL_TAC >> ACCEPT_TAC TRUTH"
worker drop-c-pass keep
expect_exec_action drop-c-pass 0 "status=built"
require_grep "from: failed-prefix checkpoint in t2" "$tmpdir/drop-c-pass.log"
exec_action_phases drop-c-pass | grep -qx "hydprunen:[1-9][0-9]*" ||
  { echo "a passing light check did not prune the root" >&2; cat "$tmpdir/drop-c-pass.result" >&2; exit 1; }
! c_files || { echo "a passing light check kept C" >&2; exit 1; }

# A light check writes its own files over what an earlier action left in
# their way: here an input file where it now needs a directory, and back.
write_toml
printf 'extra_inputs = ["data/x"]\n' >> "$project/holproject.toml"
mkdir -p "$project/data"
echo file > "$project/data/x"
write_t 'FAIL_TAC "input file"'
worker input-file
expect_exec_action input-file 1 "status=failed" "failure=proof"
rm "$project/data/x"
mkdir "$project/data/x"
echo nested > "$project/data/x/y"
write_toml
printf 'extra_inputs = ["data/x/y"]\n' >> "$project/holproject.toml"
worker input-dir keep
expect_exec_action input-dir 1 "status=failed" "failure=proof"
rm -r "$project/data/x"
echo file > "$project/data/x"
write_toml
printf 'extra_inputs = ["data/x"]\n' >> "$project/holproject.toml"
worker input-back keep
expect_exec_action input-back 1 "status=failed" "failure=proof"

# A check of a theory on a bundled dependency list records its cone's cutoff
# on the host, from the host's own manifests, and the next check there reads
# no dependency's record.  Replacing a manifest, with the same key too, makes
# the next check walk them again, as does a replacement killed after it
# changed the host's manifest generation, before or after it replaced the
# file; a check walking meanwhile records nothing.  So does a fleet worker
# running an older release on the cache, and a record the install
# contradicts.  The phases say when a record was stale or skipped, and how
# many generation bumps the action made.
export HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0
write_toml
coned() {
  local got
  got=$(exec_action_phases "$1" | sed -n 's/^cone\(hit\|write\|stale\|skip\):1$/\1/p' | paste -sd,)
  [[ "$got" == "$2" ]] ||
    { echo "worker $1 cone record: '$got', wanted '$2'" >&2; cat "$tmpdir/$1.result" "$tmpdir/$1.log" >&2; exit 1; }
}
cone_phase() {
  exec_action_phases "$1" | grep -qx "$2:1" ||
    { cat "$tmpdir/$1.result" "$tmpdir/$1.log" >&2; exit 1; }
}
cone_check() {
  write_t "ALL_TAC >> FAIL_TAC \"$1\""
  export_spec "$1" ""
  run_spec "$1" keep
  expect_exec_action "$1" 1 "status=failed" "failure=proof"
  require_grep "$1" "$tmpdir/$1.log"
  coned "$1" "$2"
}
cat > "$tmpdir/replace.sml" <<'SML'
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
val cache = valOf (OS.Process.getEnv "HOLBUILD_CACHE");
val key = valOf (OS.Process.getEnv "REPLACE_KEY");
val _ = HolbuildCache.write_action cache {key = key, text = HolbuildFileUtil.read_text (HolbuildCache.action_manifest cache key)};
val _ = OS.Process.exit OS.Process.success;
SML
generation() { cat "$worker_cache/action-locks/manifests.generation" 2>/dev/null || true; }
# replace_c [GATE] [KEY]: replaces a manifest on the worker with its own text;
# with GATE, the replacement stops there and is killed.
replace_c() {
  local before inode key=${2:-$c_key}
  before=$(generation)
  inode=$(stat -c %i "$worker_cache/actions/$key/manifest")
  if [[ -z ${1:-} ]]; then
    HOLBUILD_CACHE=$worker_cache REPLACE_KEY=$key "${HOLBUILD_POLY:-poly}" --script "$tmpdir/replace.sml" \
      > "$tmpdir/replace.out" 2>&1 || { cat "$tmpdir/replace.out" >&2; exit 1; }
    return
  fi
  rm -f "$tmpdir/replace.gate"
  mkfifo "$tmpdir/replace.gate"
  env "$1=$tmpdir/replace.gate" HOLBUILD_CACHE=$worker_cache REPLACE_KEY=$c_key \
    "${HOLBUILD_POLY:-poly}" --script "$tmpdir/replace.sml" > "$tmpdir/replace.out" 2>&1 &
  replace_pid=$!
  for _ in {1..1200}; do
    if [[ $(generation) != "$before" ]] &&
       { [[ $1 == HOLBUILD_TEST_MANIFEST_BUMPED_GATE ]] ||
         [[ $(stat -c %i "$worker_cache/actions/$c_key/manifest") != "$inode" ]]; }; then
      break
    fi
    kill -0 "$replace_pid" 2>/dev/null || { cat "$tmpdir/replace.out" >&2; exit 1; }
    sleep 0.1
  done
  [[ $(generation) != "$before" ]] || { echo "the replacement did not change the generation" >&2; exit 1; }
  [[ $1 == HOLBUILD_TEST_MANIFEST_BUMPED_GATE ||
     $(stat -c %i "$worker_cache/actions/$c_key/manifest") != "$inode" ]] ||
    { echo "the replacement did not replace the manifest" >&2; exit 1; }
}
kill_replace() { kill -9 "$replace_pid"; wait "$replace_pid" || true; replace_pid=""; }
# A check that walks, paused before it would write its record.
pause_writer() {
  replace_c
  mkdir "$tmpdir/cone.pause"
  write_t "ALL_TAC >> FAIL_TAC \"$1\""
  export_spec "$1" ""
  (HOLBUILD_TEST_CONE_WRITE_PAUSE=$tmpdir/cone.pause run_spec "$1" keep; echo "$worker_status" > "$tmpdir/$1.status") &
  writer_pid=$!
  wait_for_exec_action_marker "$tmpdir/cone.pause/reached" "$writer_pid"
}
release_writer() {
  touch "$tmpdir/cone.pause/release"
  wait "$writer_pid"
  writer_pid=""
  rm -rf "$tmpdir/cone.pause"
  worker_status=$(cat "$tmpdir/$1.status")
  expect_exec_action "$1" 1 "status=failed" "failure=proof"
  coned "$1" "${2:-stale,skip}"
}

# A passing check installs the dependencies, whose manifests the worker
# then holds.
write_t "ALL_TAC >> ACCEPT_TAC TRUTH" "(* cone-install *)"
worker cone-install
expect_exec_action cone-install 0 "status=built"
coned cone-install ""
cone_install_spec=$spec
cone_check cone-walk write
cone_phase cone-walk coneabsent
require_grep $'^holbuild: cone journal\twrite\t' "$tmpdir/remote/cas/$(result_log_hash "$tmpdir/cone-walk.result")"
# A record write marks the cone's bundle, and a hit refreshes the mark.
marks=("$worker_cache"/action-locks/cone-deps/*)
[[ ${#marks[@]} == 1 && -f ${marks[0]} ]] || { echo "a record write did not mark its bundle" >&2; exit 1; }
touch -d @946684800 "${marks[0]}"
find "$worker_cache/actions" -name manifest.stat-v1 -type f -delete
cone_check cone-hit hit
exec_action_phases cone-walk | grep -qx 'cachewalkmanifestlocaln:[1-9][0-9]*'
require_no_grep '^phase-ms=.*cachewalk' "$tmpdir/cone-hit.result"
(( $(stat -c %Y "${marks[0]}") > 946684800 )) || { echo "a record hit did not refresh its bundle mark" >&2; exit 1; }
unrelated_key=$(printf 'unrelated manifest' | sha256sum | cut -d ' ' -f1)
mkdir -p "$worker_cache/actions/$unrelated_key"
cp "$worker_cache/actions/$c_key/manifest" "$worker_cache/actions/$unrelated_key/manifest"
replace_c "" "$unrelated_key"
cone_check cone-unrelated hit
cone_phase cone-unrelated coneadvance
record=$(find "$worker_cache/action-locks" -name 'cone-*' -type f)
grep -Fx "generation=$(generation)" "$record"
cone_check cone-advanced hit
if exec_action_phases cone-advanced | grep -Fx 'coneadvance:1'; then exit 1; fi
replace_c
cone_check cone-replaced stale,write
require_grep $'^holbuild: cone journal\tstale\t' "$tmpdir/remote/cas/$(result_log_hash "$tmpdir/cone-replaced.result")"
cone_check cone-hit-again hit

flags=$worker_cache/action-locks
journal=$flags/manifests.journal-v1
cone_reason() {
  local logged
  logged="$tmpdir/remote/cas/$(result_log_hash "$tmpdir/$1.result")"
  require_grep $'^holbuild: cone journal\tstale\t[^\t]*\t[^\t]*\t[0-9]*\t'"$2"$'\t' "$logged"
}

# v0.15.76 can append a Forget reset without bumping the generation.
IFS=$'\t' read -r epoch ordinal stamp token _ < <(tail -1 "$journal")
printf '%s\t%s\t%s\t%s\tforget\t-\n' "$epoch" "$((ordinal + 1))" "$stamp" "$token" >> "$journal"
cone_check cone-reset stale,write
cone_reason cone-reset reset

# An unjournaled bump and a torn tail both recover on an otherwise quiet cache.
printf '%s' legacy-token > "$flags/manifests.generation"
cone_check cone-unjournaled stale,write
cone_reason cone-unjournaled journal-token
cone_check cone-repaired hit
printf 'torn row' >> "$journal"
cone_check cone-torn stale,write
cone_reason cone-torn invalid-journal
cone_check cone-torn-repaired hit

# A new epoch can't validate a record even when the mutation is unrelated.
truncate -s 4194304 "$journal"
replace_c "" "$unrelated_key"
cone_check cone-rotated stale,write
cone_reason cone-rotated missing-anchor
cone_check cone-rotation-rewritten hit

# The live token and the recorded anchor still match across a missing row.
ordinal=$(sed -n 's/^ordinal=//p' "$record")
replace_c "" "$unrelated_key"
replace_c "" "$unrelated_key"
awk -F '\t' -v missing="$((ordinal + 1))" '$2 != missing' "$journal" > "$tmpdir/cone-journal"
mv "$tmpdir/cone-journal" "$journal"
cone_check cone-gapped stale,write
cone_reason cone-gapped sequence-gap
cone_check cone-gap-rewritten hit

# A matching sequence number alone cannot establish the anchor.
ordinal=$(sed -n 's/^ordinal=//p' "$record")
replace_c "" "$unrelated_key"
awk -F '\t' -v OFS='\t' -v anchor="$ordinal" '$2 == anchor {$4 = "wrong-anchor-token"} 1' \
  "$journal" > "$tmpdir/cone-journal"
mv "$tmpdir/cone-journal" "$journal"
cone_check cone-anchor-token stale,write
cone_reason cone-anchor-token anchor-token
cone_check cone-anchor-rewritten hit

# The rollback reader requires the v2 header. The v3 reader also refuses a
# token-only record even if one is placed at the v3 path with the live token.
grep -Fx 'holbuild-cone-record-v3' "$record"
sed -i -e '1s/v3/v2/' -e '/^epoch=/d' -e '/^ordinal=/d' "$record"
cone_check cone-old-format write
cone_phase cone-old-format coneabsent
grep -Fx 'holbuild-cone-record-v3' "$record"

# A cached result keeps the replay rows even though no HOL child ran.
replace_c
spec=$cone_install_spec run_spec cone-cached keep
expect_exec_action cone-cached 0 "status=cached"
coned cone-cached stale,write
cone_cached_log="$tmpdir/remote/cas/$(result_log_hash "$tmpdir/cone-cached.result")"
require_grep $'^holbuild: cone journal\tstale\t' "$cone_cached_log"
require_grep $'^holbuild: cone journal\twrite\t' "$cone_cached_log"

pause_writer cone-in-flight-unrelated
replace_c "" "$unrelated_key"
release_writer cone-in-flight-unrelated stale,write
grep -Fx "generation=$(generation)" "$record"
cone_check cone-in-flight-unrelated-rewritten hit

# Killed after the generation changed: a check that walked before records
# nothing.
pause_writer cone-in-flight
replace_c HOLBUILD_TEST_MANIFEST_BUMPED_GATE
kill_replace
release_writer cone-in-flight
cone_check cone-after-bump stale,write
cone_reason cone-after-bump journal-token
cone_check cone-after-bump-rewritten hit

# Killed after it replaced the file: a check that walked before records
# nothing, and a check while the lock is held neither reads nor writes one.
pause_writer cone-in-flight-mutated
replace_c HOLBUILD_TEST_MANIFEST_MUTATED_GATE
kill_replace
release_writer cone-in-flight-mutated
replace_c HOLBUILD_TEST_MANIFEST_MUTATED_GATE
cone_check cone-held skip
kill_replace
cone_check cone-after-mutation stale,write
cone_check cone-settled hit
HOLBUILD_TEST_DEPS_BUNDLE_BYTES=1000000000 cone_check cone-inline ""
cone_phase cone-inline conenopath

# While an older release runs, the fleet worker holds the legacy lock
# shared: no check reads or writes a record.
python3 -c 'import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT)
fcntl.lockf(fd, fcntl.LOCK_SH)
open(sys.argv[2], "w").close()
time.sleep(600)' "$worker_cache/action-locks/legacy-manifests.lock" "$tmpdir/legacy.held" &
legacy_pid=$!
wait_for_exec_action_marker "$tmpdir/legacy.held" "$legacy_pid"
cone_check cone-legacy skip
kill "$legacy_pid"; wait "$legacy_pid" || true; legacy_pid=""
cone_check cone-after-legacy hit

# A record the install contradicts fails the check once, as internal, and
# goes with every other record of its generation: the retry walks.
record=$(find "$worker_cache/action-locks" -name 'cone-*' -type f)
[[ $(wc -l <<< "$record") == 1 ]] || { echo "expected one cone record: $record" >&2; exit 1; }
sed -i "s/^deps-output=.*/deps-output=$(printf '0%.0s' {1..64})/" "$record"
before=$(generation)
write_t "ALL_TAC >> ACCEPT_TAC TRUTH" "(* cone-contradicted *)"
export_spec cone-contradicted ""
run_spec cone-contradicted keep
expect_exec_action cone-contradicted 3 "status=failed" "failure=internal"
coned cone-contradicted hit
[[ ! -e "$record" ]] || { echo "the contradicted cone record survived" >&2; exit 1; }
[[ $(generation) != "$before" ]] || { echo "the contradicted record's generation survived" >&2; exit 1; }
exec_action_phases cone-contradicted | grep -qx 'manifestbumps:[1-9][0-9]*' ||
  { echo "the contradicted record's bump wasn't counted" >&2; exit 1; }
exec_action_phases cone-contradicted | grep -qx 'bumpforget:1' ||
  { echo "the contradicted record's bump wasn't counted as a forget" >&2; exit 1; }
grep -q 'exec-action after the result (ms): .* manifestbumps=[1-9]' "$tmpdir/cone-contradicted.log" ||
  { echo "the contradicted record's bump wasn't in the after-result line" >&2; exit 1; }
run_spec cone-retried keep
expect_exec_action cone-retried 0 "status=built"
coned cone-retried write

# A passing check-only run installs nothing, so a record it took is checked
# against the dependencies' records instead: one they contradict fails the
# run as internal, and the record goes.
write_t "ALL_TAC >> ACCEPT_TAC TRUTH" "(* cone-check-only *)"
export_spec cone-check-only "" --check-only
run_spec cone-check-only keep
expect_exec_action cone-check-only 0 "status=built"
coned cone-check-only hit
# The host's record of C's resident copy, not the cone record, changes,
# so the record's saved state still restores.
record=$(find "$worker_cache/action-locks" -name 'cone-*' -type f)
sig=$(sed -n 's/^blob sig //p' "$worker_cache/actions/$c_key/manifest")
grep -q "$sig" "$worker_cache/action-resident" || { echo "C's resident record has no $sig" >&2; exit 1; }
cp "$worker_cache/action-resident" "$tmpdir/action-resident"
sed -i "s/$sig/$(printf '0%.0s' {1..64})/" "$worker_cache/action-resident"
write_t "ALL_TAC >> ACCEPT_TAC TRUTH" "(* cone-check-only-contradicted *)"
export_spec cone-check-only-contradicted "" --check-only
mkdir "$tmpdir/cone.pause"
(HOLBUILD_TEST_BUILD_PAUSE=$tmpdir/cone.pause run_spec cone-check-only-contradicted keep
 echo "$worker_status" > "$tmpdir/cone-check-only-contradicted.status") &
writer_pid=$!
wait_for_exec_action_marker "$tmpdir/cone.pause/reached" "$writer_pid"
replace_c "" "$unrelated_key"
before=$(generation)
touch "$tmpdir/cone.pause/release"
wait "$writer_pid"
writer_pid=""
rm -rf "$tmpdir/cone.pause"
worker_status=$(cat "$tmpdir/cone-check-only-contradicted.status")
expect_exec_action cone-check-only-contradicted 3 "status=failed" "failure=internal"
coned cone-check-only-contradicted hit
[[ ! -e "$record" ]] || { echo "the contradicted cone record survived a check-only run" >&2; exit 1; }
[[ $(generation) != "$before" ]] || { echo "Forget kept the concurrently advanced generation" >&2; exit 1; }
cp "$tmpdir/action-resident" "$worker_cache/action-resident"

# A host that can't start a generation, here for a lock it can't take,
# walks; once it can, the next check starts one and writes.
locks=$worker_cache/action-locks
rm "$locks/manifests.generation"
mv "$locks/manifests.lock" "$tmpdir/manifests.lock"
mkdir "$locks/manifests.lock"
cone_check cone-no-generation skip
rmdir "$locks/manifests.lock"
mv "$tmpdir/manifests.lock" "$locks/manifests.lock"
cone_check cone-generation-started write
[[ -n $(generation) ]] || { echo "no generation was started" >&2; exit 1; }
unset HOLBUILD_TEST_DEPS_BUNDLE_BYTES
