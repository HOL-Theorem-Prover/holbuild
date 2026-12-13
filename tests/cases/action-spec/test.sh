#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
cleanup() {
  touch "$tmpdir/control/action-get-release" 2>/dev/null || true
  touch "$tmpdir/control/cas-put-release" 2>/dev/null || true
  cleanup_pids TERM "${export_pid:-}" "${server_pid:-}"
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT

remote_root=$tmpdir/remote
start_remote_cache_server "$remote_root" "$tmpdir/server" "$tmpdir/control"
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" spec
write_action_theorem "$project" A bool a_thm 'simp[]'
cat > "$project/src/helperLib.sml" <<'SML'
structure helperLib = struct val helper_value = 1 end
SML
printf '(*%65536s*)\n' '' >> "$project/src/helperLib.sml"
echo data > "$project/src/data.txt"
cat > "$project/src/BScript.sml" <<'SML'
Theory B
Ancestors A
Libs helperLib

fun holbuild_extra_deps (_ : string list) = ()
val _ = holbuild_extra_deps ["data.txt"]

Theorem b_thm:
  T
Proof
  simp[]
QED
SML
write_action_theorem "$project" C B c_thm 'simp[]'

# Input keys as the build plan computes them.
exec_action_client build --dry-run CTheory > "$tmpdir/plan.txt"
key_a=$(plan_input_key "$tmpdir/plan.txt" ATheory)
key_b=$(plan_input_key "$tmpdir/plan.txt" BTheory)
key_c=$(plan_input_key "$tmpdir/plan.txt" CTheory)
[[ -n "$key_a" && -n "$key_b" && -n "$key_c" ]] || { cat "$tmpdir/plan.txt" >&2; exit 1; }

# Checks one spec against its batch line: its name is its hash, its action
# text hashes to its input key, and its source line matches that text.
check_specs() {
  python3 - "$project/.holbuild/action-specs" "$1" <<'PY'
import hashlib, pathlib, re, sys
spec_dir, batch = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]).read_text().splitlines()
assert batch[0] == "holbuild-action-batch-v1", batch
for line in batch[1:]:
    fields = line.split()
    if fields[0] != "action":
        continue
    _, key, ac_key, spec_sha, target = fields
    expected_ac = hashlib.sha256(f"holbuild-remote-ac-v1\n{key}\n".encode()).hexdigest()
    assert ac_key == expected_ac, (line, expected_ac)
    data = (spec_dir / spec_sha).read_bytes()
    assert hashlib.sha256(data).hexdigest() == spec_sha, spec_sha
    head, action_text = data.split(b"\naction-text\n", 1)
    lines = head.decode().splitlines()
    assert lines[0] == "holbuild-action-spec-v1", lines[0]
    assert f"input-key={key}" in lines, (target, key)
    assert hashlib.sha256(action_text).hexdigest() == key, target
    assert f"action-text-sha256={key}" in lines, target
    assert any(re.fullmatch("deps-key=[0-9a-f]{64}", l) for l in lines), target
    assert f"target {target}" in lines, target
    source = [l.split() for l in lines if l.startswith("source ")]
    assert len(source) == 1, source
    text_lines = action_text.split(b"\n")
    assert f"package={source[0][1]}".encode() in text_lines, target
    assert f"source={source[0][2]}".encode() in text_lines, target
    assert f"source-sha256={source[0][3]}".encode() in text_lines, target
PY
}

# Nothing is cached: every theory is exported, each waiting for its parent.
exec_action_client action-spec CTheory > "$tmpdir/batch1.txt"
check_specs "$tmpdir/batch1.txt"
exec_action_client action-spec --remote-only CTheory > "$tmpdir/batch-remote-only.txt"
diff -u "$tmpdir/batch1.txt" "$tmpdir/batch-remote-only.txt"
grep '^edge' "$tmpdir/batch1.txt" | sort > "$tmpdir/edges1.txt"
printf 'edge %s %s\nedge %s %s\n' "$key_b" "$key_a" "$key_c" "$key_b" | sort > "$tmpdir/edges1.expected"
diff -u "$tmpdir/edges1.expected" "$tmpdir/edges1.txt"
[[ $(grep -c '^action' "$tmpdir/batch1.txt") -eq 3 ]] || { cat "$tmpdir/batch1.txt" >&2; exit 1; }

# Serial and concurrent checks emit identical ordered batches. Hold AC GETs
# until two are in flight: a serial exporter cannot reach the release.
exec_action_client --prefetch-concurrency 1 action-spec CTheory > "$tmpdir/batch-serial.txt"
diff -u "$tmpdir/batch1.txt" "$tmpdir/batch-serial.txt"
touch "$tmpdir/control/action-get-enable"
(cd "$project" && exec "$HOLBUILD_BIN" --remote-cache "$remote_url" \
  --prefetch-concurrency 2 action-spec CTheory) \
  > "$tmpdir/batch-parallel.txt" 2> "$tmpdir/check-progress.log" &
export_pid=$!
for _ in {1..500}; do
  count=$(cat "$tmpdir/control/action-get-count" 2>/dev/null || echo 0)
  [[ "$count" -ge 2 ]] && break
  kill -0 "$export_pid" 2>/dev/null || break
  sleep 0.01
done
[[ "$count" -eq 2 ]] || {
  echo "expected two concurrent action checks, observed $count" >&2
  exit 1
}
touch "$tmpdir/control/action-get-release"
wait "$export_pid"
unset export_pid
rm "$tmpdir/control/action-get-enable"
diff -u "$tmpdir/batch1.txt" "$tmpdir/batch-parallel.txt"
require_grep '^checking remote cache: 0/3 theories$' "$tmpdir/check-progress.log"
require_grep '^checking remote cache: 3/3 theories$' "$tmpdir/check-progress.log"
exec_action_client --quiet action-spec CTheory > "$tmpdir/batch-quiet.txt" 2> "$tmpdir/quiet.log"
diff -u "$tmpdir/batch1.txt" "$tmpdir/batch-quiet.txt"
if grep -q 'checking remote cache:' "$tmpdir/quiet.log"; then
  echo "quiet export printed progress" >&2
  exit 1
fi

spec_b=$(awk -v key="$key_b" '$1 == "action" && $2 == key { print $4 }' "$tmpdir/batch1.txt")
spec_b_path=$project/.holbuild/action-specs/$spec_b
require_grep "^file input src/data.txt " "$spec_b_path"
require_grep "^file library .holbuild/action-src/spec/src/helperLib.sml " "$spec_b_path"
require_grep "^dep theory spec:ATheory .holbuild/obj/src/ATheory $key_a\$" "$spec_b_path"
require_grep "^lib spec:helperLib .holbuild/obj/src/helperLib .uo .holbuild/action-src/spec/src/helperLib.sml\$" "$spec_b_path"
require_grep "^load object .holbuild/obj/src/ATheory\$" "$spec_b_path"
require_grep "^output dat .holbuild/obj/src/BTheory.dat\$" "$spec_b_path"
require_grep "^option tactic-timeout=2.5\$" "$spec_b_path"
if grep -q "$project" "$spec_b_path"; then
  echo "spec names the project's absolute path" >&2
  exit 1
fi

# --upload puts every spec and source in the CAS.
exec_action_client action-spec --upload CTheory > "$tmpdir/batch-upload.txt"
diff -u "$tmpdir/batch1.txt" "$tmpdir/batch-upload.txt"
for spec in $(awk '$1 == "action" { print $4 }' "$tmpdir/batch1.txt"); do
  cmp "$project/.holbuild/action-specs/$spec" "$remote_root/cas/$spec"
done
for file in BScript.sml helperLib.sml data.txt; do
  require_file "$remote_root/cas/$(sha256sum "$project/src/$file" | cut -d' ' -f1)"
done

# The uploads run concurrently too: hold CAS PUTs until two are in flight,
# which a serial uploader cannot reach.
rm -rf "$remote_root/cas"
touch "$tmpdir/control/cas-put-enable"
(cd "$project" && exec "$HOLBUILD_BIN" --remote-cache "$remote_url" \
  --prefetch-concurrency 2 action-spec --upload CTheory) \
  > "$tmpdir/batch-upload-parallel.txt" 2> "$tmpdir/upload-progress.log" &
export_pid=$!
for _ in {1..500}; do
  count=$(cat "$tmpdir/control/cas-put-count" 2>/dev/null || echo 0)
  [[ "$count" -ge 2 ]] && break
  kill -0 "$export_pid" 2>/dev/null || break
  sleep 0.01
done
[[ "$count" -eq 2 ]] || {
  echo "expected two concurrent uploads, observed $count" >&2
  exit 1
}
touch "$tmpdir/control/cas-put-release"
wait "$export_pid"
unset export_pid
rm "$tmpdir/control/cas-put-enable" "$tmpdir/control/cas-put-release"
diff -u "$tmpdir/batch1.txt" "$tmpdir/batch-upload-parallel.txt"
for spec in $(awk '$1 == "action" { print $4 }' "$tmpdir/batch1.txt"); do
  cmp "$project/.holbuild/action-specs/$spec" "$remote_root/cas/$spec"
done
total=$(sed -n 's|^uploading to remote cache: 0/\([0-9][0-9]*\) files$|\1|p' "$tmpdir/upload-progress.log")
[[ -n "$total" ]] || { cat "$tmpdir/upload-progress.log" >&2; exit 1; }
require_grep "^uploading to remote cache: $total/$total files\$" "$tmpdir/upload-progress.log"

# Resident blobs are uploaded again through both HTTP clients, without asking
# first: a cache node can answer for a blob from its own disk after its
# backing store has dropped it.
for client in libcurl cli; do
  if [[ "$client" == cli ]]; then
    export HOLBUILD_TEST_LIBCURL=libholbuild-test-no-such-curl.so
  fi
  : > "$request_log"
  exec_action_client action-spec --upload CTheory > "$tmpdir/batch-resident.txt"
  diff -u "$tmpdir/batch1.txt" "$tmpdir/batch-resident.txt"
  ! grep -q '^HEAD /cas/' "$request_log" || { echo "the export asked before uploading" >&2; exit 1; }
  [[ $(grep -c '^PUT /cas/' "$request_log") -eq 8 ]]
  unset HOLBUILD_TEST_LIBCURL
done

# A cache of one node asks again after a transient answer to an upload.
missing_spec=$(awk '$1 == "action" { print $4; exit }' "$tmpdir/batch1.txt")
rm "$remote_root/cas/$missing_spec"
echo 502 > "$tmpdir/control/cas-put-fail-once"
: > "$request_log"
exec_action_client --prefetch-concurrency 1 action-spec --upload CTheory > "$tmpdir/batch-retried.txt"
diff -u "$tmpdir/batch1.txt" "$tmpdir/batch-retried.txt"
[[ ! -e "$tmpdir/control/cas-put-fail-once" ]] || { echo "the upload was not refused once" >&2; exit 1; }
cmp "$project/.holbuild/action-specs/$missing_spec" "$remote_root/cas/$missing_spec"
# Every blob is uploaded, so the refused upload is the first one.
first_put=$(grep -m 1 '^PUT /cas/' "$request_log")
[[ $(grep -cxF "$first_put" "$request_log") -eq 2 ]] || {
  echo "expected the refused upload and its retry:" >&2
  grep '^PUT /cas/' "$request_log" >&2
  exit 1
}

# Uploads ride out answers a later try may not get, 429s, 5xxs and none at
# all, without tripping the breaker.  The one-node ring asks again after a 429
# or 5xx, so the upload itself sees 429, no answer, 500, no answer, and is
# tried again a second after each.
rm "$remote_root/cas/$missing_spec"
printf '%s\n' 503 429 drop 500 500 drop > "$tmpdir/control/cas-put-fail-once"
: > "$request_log"
if ! exec_action_client --prefetch-concurrency 1 action-spec --upload CTheory \
    > "$tmpdir/batch-transient.txt" 2> "$tmpdir/upload-transient.log"; then
  cat "$tmpdir/upload-transient.log" >&2
  exit 1
fi
diff -u "$tmpdir/batch1.txt" "$tmpdir/batch-transient.txt"
[[ ! -e "$tmpdir/control/cas-put-fail-once" ]] || { echo "not every refusal was met" >&2; exit 1; }
! grep -q 'remote cache disabled' "$tmpdir/upload-transient.log" || {
  echo "the breaker tripped:" >&2
  cat "$tmpdir/upload-transient.log" >&2
  exit 1
}
cmp "$project/.holbuild/action-specs/$missing_spec" "$remote_root/cas/$missing_spec"
first_put=$(grep -m 1 '^PUT /cas/' "$request_log")
[[ $(grep -cxF "$first_put" "$request_log") -eq 7 ]] || {
  echo "expected six refused uploads and the one that went through:" >&2
  grep '^PUT /cas/' "$request_log" >&2
  exit 1
}

# After the first upload is refused for good, the rest are skipped and the
# export fails.
rm "$remote_root/cas/$missing_spec"
echo 403 > "$tmpdir/control/cas-put-status"
: > "$request_log"
if HOLBUILD_TIMING_LOG="$tmpdir/failed-upload.timing" exec_action_client --prefetch-concurrency 1 action-spec --upload CTheory > /dev/null 2> "$tmpdir/upload-failure.log"; then
  echo "an export whose upload failed succeeded" >&2
  exit 1
fi
rm "$tmpdir/control/cas-put-status"
require_grep 'could not upload .*HTTP 403' "$tmpdir/upload-failure.log"
require_grep 'name=action_spec.upload.*status=fail' "$tmpdir/failed-upload.timing"
[[ $(grep -c '^PUT /cas/' "$request_log") -eq 1 ]] || {
  echo "uploads went on after the first failure:" >&2
  grep '^PUT /cas/' "$request_log" >&2
  exit 1
}

# Lookups that get no answer trip the remote cache's breaker before the
# uploads start: they wait out its cooldown, and the next one when the
# recovery probe, an upload, gets no answer either, then go through, so the
# export still succeeds.
touch "$tmpdir/control/ac-get-drop" "$tmpdir/control/cas-put-drop-once"
if ! exec_action_client --prefetch-concurrency 1 action-spec --upload CTheory \
    > "$tmpdir/batch-outage.txt" 2> "$tmpdir/upload-outage.log"; then
  cat "$tmpdir/upload-outage.log" >&2
  exit 1
fi
rm "$tmpdir/control/ac-get-drop"
diff -u "$tmpdir/batch1.txt" "$tmpdir/batch-outage.txt"
require_grep 'remote cache disabled for 60 seconds after 3 requests in a row failed' "$tmpdir/upload-outage.log"
require_grep 'remote cache disabled for 60 seconds after a recovery probe failed' "$tmpdir/upload-outage.log"
require_grep 'remote cache available again' "$tmpdir/upload-outage.log"
[[ ! -e "$tmpdir/control/cas-put-drop-once" ]] || { echo "no upload went unanswered" >&2; exit 1; }
cmp "$project/.holbuild/action-specs/$missing_spec" "$remote_root/cas/$missing_spec"

# Once A is in the remote cache, only B and C are left, and B waits for nothing.
exec_action_client build ATheory > "$tmpdir/build-a.log" 2>&1
exec_action_client action-spec CTheory > "$tmpdir/batch2.txt"
check_specs "$tmpdir/batch2.txt"
exec_action_client --prefetch-concurrency 1 action-spec CTheory > "$tmpdir/batch2-serial.txt"
diff -u "$tmpdir/batch2.txt" "$tmpdir/batch2-serial.txt"
awk '$1 == "action" { print $2 }' "$tmpdir/batch2.txt" | sort > "$tmpdir/actions2.txt"
printf '%s\n%s\n' "$key_b" "$key_c" | sort > "$tmpdir/actions2.expected"
diff -u "$tmpdir/actions2.expected" "$tmpdir/actions2.txt"
grep '^edge' "$tmpdir/batch2.txt" > "$tmpdir/edges2.txt"
printf 'edge %s %s\n' "$key_c" "$key_b" > "$tmpdir/edges2.expected"
diff -u "$tmpdir/edges2.expected" "$tmpdir/edges2.txt"

# A's entry whose blobs expired from the remote cache counts as uncached,
# through libcurl where the host has it and through the curl CLI.
ac_a=$(exec_action_cache_key "$key_a")
blob_a=$(awk '$1 == "blob" { print $2; exit }' "$remote_root/ac/$ac_a")
[[ -n "$blob_a" ]] || { cat "$remote_root/ac/$ac_a" >&2; exit 1; }
mv "$remote_root/cas/$blob_a" "$tmpdir/blob-a"
exec_action_client action-spec CTheory > "$tmpdir/batch-expired.txt" 2> "$tmpdir/batch-expired.err"
[[ $(grep -c '^action' "$tmpdir/batch-expired.txt") -eq 3 ]] || { cat "$tmpdir/batch-expired.txt" >&2; exit 1; }
if grep -q "using the curl command" "$tmpdir/batch-expired.err"; then cat "$tmpdir/batch-expired.err" >&2; exit 1; fi
HOLBUILD_TEST_LIBCURL=libholbuild-test-no-such-curl.so exec_action_client action-spec CTheory > "$tmpdir/batch-expired-cli.txt"
[[ $(grep -c '^action' "$tmpdir/batch-expired-cli.txt") -eq 3 ]] || { cat "$tmpdir/batch-expired-cli.txt" >&2; exit 1; }
exec_action_client --prefetch-concurrency 1 action-spec CTheory > "$tmpdir/batch-expired-serial.txt"
diff -u "$tmpdir/batch-expired.txt" "$tmpdir/batch-expired-serial.txt"
mv "$tmpdir/blob-a" "$remote_root/cas/$blob_a"

# A stricter timeout than A's entry was built with makes A uncached again.
exec_action_client action-spec --tactic-timeout 1 ATheory > "$tmpdir/batch-strict.txt"
[[ $(grep -c '^action' "$tmpdir/batch-strict.txt") -eq 1 ]] || { cat "$tmpdir/batch-strict.txt" >&2; exit 1; }

# Excluded actions are refused with their name and reason.
expect_refusal() {
  local pattern=$1
  shift
  if exec_action_client action-spec "$@" > "$tmpdir/refused.log" 2>&1; then
    echo "action-spec unexpectedly succeeded: $*" >&2
    exit 1
  fi
  grep -q -- "$pattern" "$tmpdir/refused.log" || { cat "$tmpdir/refused.log" >&2; require_grep "$pattern" "$tmpdir/refused.log"; }
}

# The export has opened the library descriptor when sha256sum receives it.
(
  export EXPORT_HASH_SOURCE="$project/src/helperLib.sml"
  export EXPORT_HASH_FIXTURE="$tmpdir/export-hash"
  export EXPORT_HASH_SHA256SUM
  EXPORT_HASH_SHA256SUM=$(command -v sha256sum)
  mkdir -p "$EXPORT_HASH_FIXTURE/bin"
  cp -p "$EXPORT_HASH_SOURCE" "$EXPORT_HASH_FIXTURE/original"
  exec_action_client action-spec BTheory > "$tmpdir/batch-before-link.txt"
  cat > "$EXPORT_HASH_FIXTURE/bin/sha256sum" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ $# == 0 && /dev/stdin -ef "$EXPORT_HASH_SOURCE" ]]; then
  echo hash >> "$EXPORT_HASH_FIXTURE/$EXPORT_HASH_RACE.calls"
  case "$EXPORT_HASH_RACE" in
    link|rewrite)
      if [[ ! -e "$EXPORT_HASH_FIXTURE/$EXPORT_HASH_RACE.link" ]]; then
        if [[ "$EXPORT_HASH_RACE" == rewrite ]]; then
          printf 'structure helperLib = struct val helper_value = 2 end\n' |
            dd of="$EXPORT_HASH_SOURCE" conv=notrunc status=none
          touch -r "$EXPORT_HASH_FIXTURE/original" "$EXPORT_HASH_SOURCE"
        fi
        ln "$EXPORT_HASH_SOURCE" "$EXPORT_HASH_FIXTURE/$EXPORT_HASH_RACE.link"
      fi
      ;;
    busy) ln "$EXPORT_HASH_SOURCE" "$EXPORT_HASH_FIXTURE/busy.$$" ;;
  esac
fi
exec "$EXPORT_HASH_SHA256SUM" "$@"
SH
  chmod +x "$EXPORT_HASH_FIXTURE/bin/sha256sum"
  export PATH="$EXPORT_HASH_FIXTURE/bin:$PATH"
  export HOLBUILD_TEST_LIBCRYPTO=libholbuild-test-no-such-crypto.so

  EXPORT_HASH_RACE=link exec_action_client action-spec BTheory > "$tmpdir/batch-linked.txt"
  diff -u "$tmpdir/batch-before-link.txt" "$tmpdir/batch-linked.txt"
  EXPORT_HASH_RACE=busy expect_refusal 'file changed while exporting:' BTheory
  EXPORT_HASH_RACE=rewrite expect_refusal 'library changed since the build was planned:' BTheory
  for race in link busy rewrite; do
    [[ $(wc -l < "$EXPORT_HASH_FIXTURE/$race.calls") -eq 2 ]]
  done
  cp "$EXPORT_HASH_FIXTURE/original" "$EXPORT_HASH_SOURCE"
)

exec_action_client action-spec --force=theory CTheory > "$tmpdir/batch-forced.txt"
require_grep '^action .* spec:CTheory$' "$tmpdir/batch-forced.txt"
forced_spec=$(action_field "$tmpdir/batch-forced.txt" spec:CTheory 4)
require_grep '^option force=true$' "$project/.holbuild/action-specs/$forced_spec"

echo outside > "$tmpdir/outside.txt"
cat > "$project/src/DScript.sml" <<'SML'
Theory D
Ancestors bool

fun holbuild_extra_deps (_ : string list) = ()
val _ = holbuild_extra_deps ["../../outside.txt"]
SML
expect_refusal "spec:DTheory can't run remotely: its extra input ../outside.txt lies outside its package root" DTheory
rm "$project/src/DScript.sml"

cp "$project/holproject.toml" "$tmpdir/holproject.toml.orig"
cat >> "$project/holproject.toml" <<'TOML'

[actions.ATheory]
always_reexecute = true
TOML
expect_refusal "spec:ATheory can't run remotely: it sets always_reexecute" CTheory

cp "$tmpdir/holproject.toml.orig" "$project/holproject.toml"
cat >> "$project/holproject.toml" <<'TOML'

[actions.ATheory]
cache = false
TOML
expect_refusal "spec:ATheory can't run remotely: it sets cache = false" CTheory

if (cd "$project" && env -u HOLBUILD_REMOTE_CACHE_URL "$HOLBUILD_BIN" action-spec CTheory) > "$tmpdir/no-remote.log" 2>&1; then
  echo "action-spec without a remote cache unexpectedly succeeded" >&2
  exit 1
fi
require_grep "action-spec needs a remote cache" "$tmpdir/no-remote.log"

# An uncached toolchain must fail without building HOL locally.
fake_hol=$tmpdir/fake-hol
write_fake_hol "$fake_hol"
fake_rev=$(init_git_repo "$fake_hol")
mkdir -p "$tmpdir/fake-project"
cat > "$tmpdir/fake-project/holproject.toml" <<TOML
[holbuild]
schema = 2
minimum_version = "0.10.0"

[project]
name = "spec-fake"

[dependencies.hol]
git = "$fake_hol"
rev = "$fake_rev"
TOML
: > "$tmpdir/fake-build-count"
status=0
(cd "$tmpdir/fake-project" &&
  HOLBUILD_CACHE=$tmpdir/fake-cache \
  HOLBUILD_TEST_BUILD_COUNT=$tmpdir/fake-build-count \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" action-spec --remote-only) \
  > "$tmpdir/toolchain-only.log" 2>&1 || status=$?
[[ $status -eq 75 ]] || { cat "$tmpdir/toolchain-only.log" >&2; echo "wanted 75, got $status" >&2; exit 1; }
# It names what it looked for, so a failure elsewhere can be traced.
require_grep "HOL toolchain could not be restored from a cache, and --remote-only builds nothing locally (HOL rev $fake_rev, toolchain key [0-9a-f]\{64\}, remote archive key [0-9a-f]\{64\})" "$tmpdir/toolchain-only.log"
[[ ! -s "$tmpdir/fake-build-count" ]] || { cat "$tmpdir/fake-build-count" >&2; exit 1; }
