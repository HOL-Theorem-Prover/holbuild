#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
background_pids=()

stop_remote_cache_server() {
  if [[ -n "${server_pid:-}" ]]; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
    server_pid=
  fi
}

cleanup() {
  local pid
  for pid in ${background_pids[@]+"${background_pids[@]}"}; do
    kill "$pid" 2>/dev/null || true
  done
  stop_remote_cache_server
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT

write_project() {
  write_simple_project "$1" remote-cache-test
  write_action_theorem "$1" A bool a_thm 'simp[]'
}

run_traced_build() (
  local project=$1 cache=$2
  shift 2
  cd "$project" && HOLBUILD_CACHE="$cache" HOLBUILD_CACHE_TRACE=1 "$HOLBUILD_BIN" "$@"
)

start_publisher() {
  local project=$1
  local cache=$2
  local timeout=$3
  local log=$4
  (
    cd "$project"
    HOLBUILD_CACHE="$cache" HOLBUILD_CACHE_TRACE=1 \
      "$HOLBUILD_BIN" --remote-cache "$remote_url" build --tactic-timeout "$timeout" ATheory
  ) > "$log" 2>&1 &
  publisher_pid=$!
  background_pids+=("$publisher_pid")
}

wait_for_file() {
  local path=$1
  local attempt
  for ((attempt = 0; attempt < 6000; attempt++)); do
    [[ -f "$path" ]] && return
    sleep 0.01
  done
  echo "timed out waiting for fixture event: $path" >&2
  return 1
}

wait_for_publisher() {
  local pid=$1
  local log=$2
  if ! wait "$pid"; then
    cat "$log" >&2
    return 1
  fi
}

action_put_count() {
  awk '/^PUT \/ac\// { count++ } END { print count+0 }' "$request_log"
}

remote_theory_action_path() {
  python3 - "$remote_root" <<'PY'
import pathlib
import sys

actions = []
for action in (pathlib.Path(sys.argv[1]) / "ac").glob("*"):
    data = action.read_bytes()
    if b"manifest-text-v1\nholbuild-cache-action-v4\n" in data:
        actions.append(action)
if len(actions) != 1:
    raise SystemExit(f"expected one remote theory action, found {len(actions)}")
print(actions[0])
PY
}

mutate_remote_manifest() {
  local action=$1
  local mutation=$2
  local value=${3:-}
  python3 - "$action" "$mutation" "$value" <<'PY'
import hashlib
import pathlib
import re
import sys

action = pathlib.Path(sys.argv[1])
mutation = sys.argv[2]
value = sys.argv[3].encode()
marker = b"manifest-text-v1\n"
header, manifest = action.read_bytes().split(marker, 1)

if mutation == "timeout":
    manifest, count = re.subn(
        rb"(?m)^proof-timeout=[^\n]*$",
        b"proof-timeout=" + value,
        manifest,
        count=1,
    )
elif mutation == "missing-timeout":
    manifest, count = re.subn(rb"(?m)^proof-timeout=[^\n]*\n", b"", manifest, count=1)
elif mutation == "blank":
    manifest, count = manifest.replace(
        b"load-metadata-v1\n", b"load-metadata-v1\n\n", 1
    ), 1
elif mutation == "trailing":
    manifest, count = manifest + b"\n", 1
else:
    raise SystemExit(f"unknown manifest mutation: {mutation}")
if count != 1:
    raise SystemExit(f"manifest mutation {mutation} did not apply exactly once")

header = re.sub(
    rb"(?m)^manifest-sha256 [^\n]*$",
    b"manifest-sha256 " + hashlib.sha256(manifest).hexdigest().encode(),
    header,
)
header = re.sub(
    rb"(?m)^manifest-size [^\n]*$",
    b"manifest-size " + str(len(manifest)).encode(),
    header,
)
action.write_bytes(header + marker + manifest)
PY
}

assert_server_action_paths() {
  python3 - "$request_log" <<'PY'
import pathlib
import re
import sys

requests = pathlib.Path(sys.argv[1]).read_text().splitlines()
paths = [request.split(" ", 1)[1] for request in requests]
action_paths = [path for path in paths if path.startswith("/ac/")]
if not action_paths:
    raise SystemExit("remote cache server observed no action-cache requests")
invalid_paths = [path for path in action_paths
                 if re.fullmatch(r"/ac/[a-f0-9]{64}", path) is None]
if invalid_paths:
    raise SystemExit(
        "remote cache server observed invalid action-cache paths: "
        + ", ".join(invalid_paths)
    )
PY
}

assert_remote_proof_timeout() {
  local expected=$1
  python3 - "$remote_root" "$expected" <<'PY'
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
expected = sys.argv[2]
marker = "manifest-text-v1\n"
timeouts = []
for action in (root / "ac").glob("*"):
    text = action.read_text()
    if marker not in text:
        continue
    manifest = text.split(marker, 1)[1]
    if not manifest.startswith("holbuild-cache-action-v4\n"):
        continue
    fields = [line.split("=", 1)[1]
              for line in manifest.splitlines()
              if line.startswith("proof-timeout=")]
    if len(fields) != 1:
        raise SystemExit(f"remote theory action has {len(fields)} proof-timeout fields")
    timeouts.append(fields[0])
if timeouts != [expected]:
    raise SystemExit(f"expected remote proof-timeout {expected}, found {timeouts}")
PY
}

remote_root=$tmpdir/remote
remote_control=$tmpdir/control
start_remote_cache_server "$remote_root" "$tmpdir/server" "$remote_control"

# The fixture replaces an object rather than rewriting it, so a GET that has it open while a
# PUT replaces it still reads the whole old object.
curl -q -sf -X PUT --data-binary 'old object' "$remote_url/fixture-replace"
exec {held}< "$remote_root/fixture-replace"
curl -q -sf -X PUT --data-binary 'new' "$remote_url/fixture-replace"
[[ $(cat <&"$held") == 'old object' ]] || { echo "the cache fixture's PUT rewrote an open object in place" >&2; exit 1; }
exec {held}<&-
[[ $(curl -q -sf "$remote_url/fixture-replace") == new ]] || { echo "the cache fixture didn't serve the replacing PUT's object" >&2; exit 1; }
rm "$remote_root/fixture-replace"
: > "$request_log"

first=$tmpdir/first
second=$tmpdir/second
write_project "$first"
write_project "$second"

first_cache=$tmpdir/cache-first
second_cache=$tmpdir/cache-second
third_cache=$tmpdir/cache-third
fourth_cache=$tmpdir/cache-fourth
fifth_cache=$tmpdir/cache-fifth
sixth_cache=$tmpdir/cache-sixth
weaker_cache=$tmpdir/cache-weaker
for cache in "$first_cache" "$second_cache" "$third_cache" "$fourth_cache" \
             "$fifth_cache" "$sixth_cache" "$weaker_cache"; do
  link_hol_toolchain_cache "$cache"
done

mkdir -p "$tmpdir/no-zstd"
cat > "$tmpdir/no-zstd/zstd" <<'SH'
#!/usr/bin/env bash
echo 'unexpected zstd command' >&2
exit 99
SH
chmod +x "$tmpdir/no-zstd/zstd"

first_log=$tmpdir/first.log
PATH="$tmpdir/no-zstd:$PATH" run_traced_build "$first" "$first_cache" \
  --remote-cache "$remote_url" build --tactic-timeout 0 ATheory > "$first_log" 2>&1
require_no_grep 'unexpected zstd command' "$first_log"
require_grep "ATheory built" "$first_log"
require_grep "remote cache published:" "$first_log"
require_grep "remote cache PUT .*/cas/[0-9a-f]* wall=[0-9]*ms 20[014] bytes=[0-9]*" "$first_log"
if [[ -r /proc/pressure/cpu ]]; then
  require_grep "system cpu pressure some delta: [0-9]*us" "$first_log"
fi
assert_remote_proof_timeout none
weak_action=$tmpdir/weak-action
cp "$(remote_theory_action_path)" "$weak_action"

second_log=$tmpdir/second.log
PATH="$tmpdir/no-zstd:$PATH" run_traced_build "$second" "$second_cache" \
  --remote-cache "$remote_url" build --tactic-timeout 180 ATheory > "$second_log" 2>&1
require_no_grep 'unexpected zstd command' "$second_log"
require_grep "entry passed over" "$second_log"
if grep -q "remote cache \(hydrated\|prefetched\):\|insufficient tactic-timeout contract" "$second_log"; then
  echo "a build copied a remote entry too weak for it" >&2
  cat "$second_log" >&2
  exit 1
fi
require_grep "ATheory built" "$second_log"
require_grep "remote cache published:" "$second_log"
assert_remote_proof_timeout 180.0

# The cache still serves the weak entry after the store has replaced it.
strong_ac=$(basename "$(remote_theory_action_path)")
cp "$weak_action" "$remote_control/ac-stale-$strong_ac"
# Count only revalidation requests from this build.
rm -f "$remote_control/no-cache-gets"
revalidated_log=$tmpdir/revalidated.log
run_traced_build "$first" "$first_cache" \
  --remote-cache "$remote_url" build --tactic-timeout 180 ATheory > "$revalidated_log" 2>&1
require_grep "ATheory restored from cache" "$revalidated_log"
require_grep "^$strong_ac\$" "$remote_control/no-cache-gets"
if grep -q "ATheory built" "$revalidated_log"; then
  echo "a build rebuilt an entry the store holds past a stale weak copy" >&2
  cat "$revalidated_log" >&2
  exit 1
fi
rm -f "$remote_control/no-cache-gets"

equal_action=$(remote_theory_action_path)
equal_action_before=$tmpdir/equal-action.before
cp "$equal_action" "$equal_action_before"
equal_puts_before=$(action_put_count)
equal_log=$tmpdir/equal.log
run_traced_build "$second" "$second_cache" \
  --remote-cache "$remote_url" build --force --tactic-timeout 180 ATheory > "$equal_log" 2>&1
require_grep "ATheory built" "$equal_log"
require_grep "remote cache published:" "$equal_log"
equal_puts_after=$(action_put_count)
if [[ "$equal_puts_after" != "$equal_puts_before" ]]; then
  echo "equal timeout publication issued an action PUT" >&2
  exit 1
fi
cmp "$equal_action_before" "$equal_action" || {
  echo "equal timeout publication changed resident action bytes" >&2
  exit 1
}

# A client rebuild restores the contract on a retired remote entry with intact blobs.
mutate_remote_manifest "$equal_action" missing-timeout
retired_remote=$tmpdir/retired-remote
retired_remote_cache=$tmpdir/cache-retired-remote
write_project "$retired_remote"
link_hol_toolchain_cache "$retired_remote_cache"
run_traced_build "$retired_remote" "$retired_remote_cache" \
  --remote-cache "$remote_url" build --tactic-timeout 180 ATheory > "$tmpdir/retired-remote.log" 2>&1
require_grep 'ATheory built' "$tmpdir/retired-remote.log"
assert_remote_proof_timeout 180.0

third=$tmpdir/third
write_project "$third"
cat > "$third/.holconfig.toml" <<TOML
[build]
tactic_timeout = 180

[remote_cache]
url = "$remote_url"
TOML
third_log=$tmpdir/third.log
# Downloads stage beside blobs/, not in tmp/: the two may be on different
# filesystems, where publishing would copy and re-hash every blob.
mkdir -p "$third_cache/tmp"
chmod a-w "$third_cache/tmp"
run_traced_build "$third" "$third_cache" build ATheory > "$third_log" 2>&1
require_grep "remote cache \(hydrated\|prefetched\):" "$third_log"
require_grep "remote cache GET .*/cas/[0-9a-f]* wall=[0-9]*ms 200 bytes=[0-9]*" "$third_log"
require_grep "cache hit: ATheory" "$third_log"
require_grep "ATheory restored from cache" "$third_log"
if grep -q "ATheory built" "$third_log"; then
  echo "third build ignored .holconfig.toml remote cache default" >&2
  cat "$third_log" >&2
  exit 1
fi

third_manifest=$(find "$third_cache/actions" -name manifest)
require_grep '^holbuild-cache-action-v4$' "$third_manifest"
sed -i 's/^holbuild-cache-action-v4$/holbuild-cache-action-v3/' "$third_manifest"
retired_local=$tmpdir/retired-local
write_project "$retired_local"
retired_local_log=$tmpdir/retired-local.log
run_traced_build "$retired_local" "$third_cache" --remote-cache "$remote_url" \
  build --tactic-timeout 180 ATheory > "$retired_local_log" 2>&1 ||
  { cat "$retired_local_log" >&2; exit 1; }
require_grep 'ATheory restored from cache' "$retired_local_log"
require_grep '^holbuild-cache-action-v4$' "$third_manifest"

fourth=$tmpdir/fourth
write_project "$fourth"
fourth_log=$tmpdir/fourth.log
run_traced_build "$fourth" "$fourth_cache" \
  --remote-cache "$remote_url" build --tactic-timeout 60 ATheory > "$fourth_log" 2>&1
require_grep "entry passed over" "$fourth_log"
require_grep "ATheory built" "$fourth_log"
assert_remote_proof_timeout 60.0

remote_action=$(remote_theory_action_path)
clean_remote_action=$tmpdir/remote-action-60.clean
cp "$remote_action" "$clean_remote_action"

for invalid_timeout in 60.0junk 0.0 '~1.0' 1e-999 inf nan; do
  cp "$clean_remote_action" "$remote_action"
  mutate_remote_manifest "$remote_action" timeout "$invalid_timeout"
  invalid_before=$tmpdir/invalid-$invalid_timeout.before
  cp "$remote_action" "$invalid_before"
  invalid_log=$tmpdir/invalid-$invalid_timeout.log
  run_traced_build "$fourth" "$fourth_cache" \
    --remote-cache "$remote_url" build --force --tactic-timeout 30 ATheory > "$invalid_log" 2>&1
  require_grep "cache manifest invalid proof-timeout" "$invalid_log"
  cmp "$invalid_before" "$remote_action" || {
    echo "malformed remote timeout $invalid_timeout was replaced" >&2
    exit 1
  }
done

for byte_mutation in blank trailing; do
  cp "$clean_remote_action" "$remote_action"
  mutate_remote_manifest "$remote_action" "$byte_mutation"
  byte_before=$tmpdir/$byte_mutation-action.before
  cp "$remote_action" "$byte_before"
  byte_log=$tmpdir/$byte_mutation-action.log
  run_traced_build "$fourth" "$fourth_cache" \
    --remote-cache "$remote_url" build --force --tactic-timeout 30 ATheory > "$byte_log" 2>&1
  require_grep "resident manifest differs outside proof-timeout" "$byte_log"
  cmp "$byte_before" "$remote_action" || {
    echo "$byte_mutation non-timeout bytes were replaced" >&2
    exit 1
  }
done
cp "$clean_remote_action" "$remote_action"

fifth=$tmpdir/fifth
write_project "$fifth"
fifth_log=$tmpdir/fifth.log
run_traced_build "$fifth" "$fifth_cache" \
  --remote-cache "$remote_url" build --tactic-timeout 180 ATheory > "$fifth_log" 2>&1
require_grep "ATheory restored from cache" "$fifth_log"
if grep -q "ATheory built" "$fifth_log"; then
  echo "stronger remote timeout contract was not reused" >&2
  cat "$fifth_log" >&2
  exit 1
fi

sixth=$tmpdir/sixth
write_project "$sixth"
sixth_log=$tmpdir/sixth.log
run_traced_build "$sixth" "$sixth_cache" \
  --remote-cache "$remote_url" build --tactic-timeout 0 ATheory > "$sixth_log" 2>&1
require_grep "ATheory restored from cache" "$sixth_log"
if grep -q "ATheory built" "$sixth_log"; then
  echo "finite remote timeout contract did not satisfy unlimited request" >&2
  cat "$sixth_log" >&2
  exit 1
fi

weaker=$tmpdir/weaker
write_project "$weaker"
weaker_log=$tmpdir/weaker.log
run_traced_build "$weaker" "$weaker_cache" \
  --remote-cache "$remote_url" build --force --tactic-timeout 180 ATheory > "$weaker_log" 2>&1
require_grep "ATheory built" "$weaker_log"
assert_remote_proof_timeout 60.0

weaker_manifest=$(find "$weaker_cache/actions" -type f -name manifest -print -quit)
require_file "$weaker_manifest"
python3 - "$weaker_manifest" <<'PY'
import pathlib
import sys

manifest = pathlib.Path(sys.argv[1])
lines = manifest.read_text().splitlines()
lines[lines.index("proof-timeout=180.0")] = "proof-timeout=none"
manifest.write_text("\n".join(lines) + "\n")
PY
unlimited_publish_log=$tmpdir/unlimited-publish.log
run_traced_build "$weaker" "$weaker_cache" \
  --remote-cache "$remote_url" build --force --tactic-timeout 0 ATheory > "$unlimited_publish_log" 2>&1
require_grep "ATheory built" "$unlimited_publish_log"
assert_remote_proof_timeout 60.0
clean_weaker_manifest=$tmpdir/weaker-manifest.clean
cp "$weaker_manifest" "$clean_weaker_manifest"

python3 - "$weaker_manifest" <<'PY'
import pathlib
import sys

manifest = pathlib.Path(sys.argv[1])
lines = manifest.read_text().splitlines()
lines.insert(lines.index("load-metadata-v1") + 1, "mldep DifferentTheory")
manifest.write_text("\n".join(lines) + "\n")
PY
conflict_log=$tmpdir/conflict.log
run_traced_build "$weaker" "$weaker_cache" \
  --remote-cache "$remote_url" build --force --tactic-timeout 0 ATheory > "$conflict_log" 2>&1
require_grep "resident manifest differs outside proof-timeout" "$conflict_log"
assert_remote_proof_timeout 60.0

cp "$clean_weaker_manifest" "$weaker_manifest"
different_output=$tmpdir/different-output.dat
printf 'different valid cached output\n' > "$different_output"
different_output_hash=$(sha256sum "$different_output" | cut -d' ' -f1)
cp "$different_output" "$weaker_cache/blobs/$different_output_hash"
python3 - "$weaker_manifest" "$different_output_hash" <<'PY'
import pathlib
import sys

manifest = pathlib.Path(sys.argv[1])
different_hash = sys.argv[2]
lines = manifest.read_text().splitlines()
lines[lines.index("proof-timeout=none")] = "proof-timeout=30.0"
dat_lines = [index for index, line in enumerate(lines) if line.startswith("blob dat ")]
if len(dat_lines) != 1:
    raise SystemExit(f"expected one dat output, found {len(dat_lines)}")
lines[dat_lines[0]] = f"blob dat {different_hash}"
manifest.write_text("\n".join(lines) + "\n")
PY
output_action_before=$tmpdir/output-action.before
cp "$remote_action" "$output_action_before"
output_conflict_log=$tmpdir/output-conflict.log
run_traced_build "$weaker" "$weaker_cache" \
  --remote-cache "$remote_url" build --force --tactic-timeout 30 ATheory > "$output_conflict_log" 2>&1
require_grep "resident manifest differs outside proof-timeout" "$output_conflict_log"
cmp "$output_action_before" "$remote_action" || {
  echo "different output reference changed resident action bytes" >&2
  exit 1
}
assert_remote_proof_timeout 60.0

discrepancy=$tmpdir/discrepancy
write_project "$discrepancy"
discrepancy_cache=$tmpdir/cache-discrepancy
link_hol_toolchain_cache "$discrepancy_cache"
discrepancy_metadata=$discrepancy/.holbuild/dep/remote-cache-test/src/AScript.sml.key

discrepancy_restore_log=$tmpdir/discrepancy-restore.log
run_traced_build "$discrepancy" "$discrepancy_cache" \
  --remote-cache "$remote_url" build \
  --allow-cache-timeout-discrepancy --tactic-timeout 30 ATheory > "$discrepancy_restore_log" 2>&1
require_grep "remote cache \(hydrated\|prefetched\):" "$discrepancy_restore_log"
require_grep "ATheory restored from cache" "$discrepancy_restore_log"
require_grep '^proof_timeout=60.0$' "$discrepancy_metadata"

discrepancy_up_to_date_log=$tmpdir/discrepancy-up-to-date.log
(cd "$discrepancy" && HOLBUILD_CACHE="$discrepancy_cache" \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" --verbose build \
  --allow-cache-timeout-discrepancy --tactic-timeout 30 ATheory) > "$discrepancy_up_to_date_log" 2>&1
require_grep "ATheory is up to date" "$discrepancy_up_to_date_log"
require_grep '^proof_timeout=60.0$' "$discrepancy_metadata"

discrepancy_strict_log=$tmpdir/discrepancy-strict.log
run_traced_build "$discrepancy" "$discrepancy_cache" \
  --remote-cache "$remote_url" build \
  --tactic-timeout 30 ATheory > "$discrepancy_strict_log" 2>&1
require_grep "insufficient tactic-timeout contract" "$discrepancy_strict_log"
require_grep "ATheory built" "$discrepancy_strict_log"
require_grep '^proof_timeout=30.0$' "$discrepancy_metadata"
assert_remote_proof_timeout 30.0

assert_server_action_paths

stop_remote_cache_server

remote_root=$tmpdir/race-converges-remote
race_control=$tmpdir/race-converges-control
start_remote_cache_server "$remote_root" "$tmpdir/race-converges-server" "$race_control"

race_weak=$tmpdir/race-weak-none
race_strong=$tmpdir/race-strong-180
race_weak_cache=$tmpdir/race-weak-none-cache
race_strong_cache=$tmpdir/race-strong-180-cache
write_project "$race_weak"
write_project "$race_strong"
link_hol_toolchain_cache "$race_weak_cache"
link_hol_toolchain_cache "$race_strong_cache"

touch "$race_control/action-put-1-before-enable"
touch "$race_control/action-put-2-after-enable"
race_weak_log=$tmpdir/race-weak-none.log
start_publisher "$race_weak" "$race_weak_cache" 0 "$race_weak_log"
race_weak_pid=$publisher_pid
wait_for_file "$race_control/action-put-1-before-event"

race_strong_log=$tmpdir/race-strong-180.log
start_publisher "$race_strong" "$race_strong_cache" 180 "$race_strong_log"
race_strong_pid=$publisher_pid
wait_for_file "$race_control/action-put-2-after-event"
touch "$race_control/action-put-1-before-release"
wait_for_publisher "$race_weak_pid" "$race_weak_log"
touch "$race_control/action-put-2-after-release"
wait_for_publisher "$race_strong_pid" "$race_strong_log"

require_grep "remote cache published:" "$race_strong_log"
assert_remote_proof_timeout 180.0
if [[ $(action_put_count) != 3 ]]; then
  echo "none/180 race did not retry exactly once" >&2
  exit 1
fi
assert_server_action_paths
stop_remote_cache_server

remote_root=$tmpdir/race-exhausts-remote
race_control=$tmpdir/race-exhausts-control
start_remote_cache_server "$remote_root" "$tmpdir/race-exhausts-server" "$race_control"

race_weak_pids=()
race_weak_logs=()
for ordinal in 1 2 3; do
  weak_project=$tmpdir/race-weak-180-$ordinal
  weak_cache=$tmpdir/race-weak-180-cache-$ordinal
  weak_log=$tmpdir/race-weak-180-$ordinal.log
  write_project "$weak_project"
  link_hol_toolchain_cache "$weak_cache"
  touch "$race_control/action-put-$ordinal-before-enable"
  start_publisher "$weak_project" "$weak_cache" 180 "$weak_log"
  race_weak_pids+=("$publisher_pid")
  race_weak_logs+=("$weak_log")
  wait_for_file "$race_control/action-put-$ordinal-before-event"
done

for ordinal in 4 5 6; do
  touch "$race_control/action-put-$ordinal-after-enable"
done
race_strong=$tmpdir/race-strong-60
race_strong_cache=$tmpdir/race-strong-60-cache
race_strong_log=$tmpdir/race-strong-60.log
write_project "$race_strong"
link_hol_toolchain_cache "$race_strong_cache"
start_publisher "$race_strong" "$race_strong_cache" 60 "$race_strong_log"
race_strong_pid=$publisher_pid

for round in 1 2 3; do
  strong_ordinal=$((round + 3))
  wait_for_file "$race_control/action-put-$strong_ordinal-after-event"
  touch "$race_control/action-put-$round-before-release"
  wait_for_publisher "${race_weak_pids[$((round - 1))]}" \
    "${race_weak_logs[$((round - 1))]}"
  touch "$race_control/action-put-$strong_ordinal-after-release"
done
wait_for_publisher "$race_strong_pid" "$race_strong_log"

require_grep "weaker proof-timeout observed after publication" "$race_strong_log"
if grep -q "remote cache published:" "$race_strong_log"; then
  echo "retry-exhausted publication reported success" >&2
  exit 1
fi
assert_remote_proof_timeout 180.0
if [[ $(action_put_count) != 6 ]]; then
  echo "180/60 race did not stop after three strong publication attempts" >&2
  exit 1
fi
assert_server_action_paths

ring_seed=$(remote_theory_action_path)
stop_remote_cache_server
ring_dir=$tmpdir/ring
ring_urls=()
for node in one two three four; do
  start_remote_cache_server "$ring_dir/$node/store" "$ring_dir/$node/state" "$ring_dir/$node/control"
  ring_urls+=("$remote_url")
  background_pids+=("$server_pid")
  server_pid=
done
# The preferred replica already has a strong contract. Rebuilding at that
# timeout must repair the weaker backup without rewriting the preferred copy.
ring_action=$(basename "$ring_seed")
primary=$(python3 - "$ring_action" "${ring_urls[@]:0:2}" <<'PY'
import hashlib
import sys

digest = sys.argv[1]
print(max(range(2), key=lambda i: hashlib.sha256(f"{sys.argv[i + 2]}:{digest}".encode()).digest()))
PY
)
ring_nodes=(one two)
primary_action=$ring_dir/${ring_nodes[$primary]}/store/ac/$ring_action
backup_action=$ring_dir/${ring_nodes[$((1-primary))]}/store/ac/$ring_action
mkdir -p "$(dirname "$primary_action")" "$(dirname "$backup_action")"
cp "$ring_seed" "$primary_action"
cp "$ring_seed" "$backup_action"
mutate_remote_manifest "$primary_action" timeout 60.0
cp "$primary_action" "$tmpdir/ring-primary.before"
run_traced_build "$race_strong" "$race_strong_cache" \
  --remote-cache "${ring_urls[0]},${ring_urls[1]}" build --force --tactic-timeout 60 ATheory \
  > "$ring_dir/repair.log" 2>&1
require_grep 'remote cache published:' "$ring_dir/repair.log"
cmp "$tmpdir/ring-primary.before" "$primary_action"
cmp "$primary_action" "$backup_action"

# The remaining direct SML cache API assertions cover the reference driver.
find "$ring_dir/one/store" "$ring_dir/two/store" -type f -delete
python3 - "$ring_dir" "${ring_urls[@]:0:2}" <<'PY'
import hashlib
import pathlib
import sys

nodes = sys.argv[2:]
vectors = []
owners = set()
for i in range(32):
    digest = hashlib.sha256(str(i).encode()).hexdigest()
    ranked = sorted(nodes, key=lambda url: hashlib.sha256(f"{url}:{digest}".encode()).hexdigest(), reverse=True)
    owners.add(ranked[0])
    vectors.append(" ".join([digest, *ranked]))
assert owners == set(nodes)
ring_dir = pathlib.Path(sys.argv[1])
(ring_dir / "vectors").write_text("\n".join(vectors))
with (ring_dir / "large-listed").open("wb") as blob:
    blob.truncate(64 * 1024 * 1024)
PY
large_listed_hash=$(sha256sum "$ring_dir/large-listed" | cut -d' ' -f1)
HOLBUILD_CACHE_TRACE=1 RING_DIR="$ring_dir" RING_TRANSPORT=libcurl \
  RING_LARGE_LISTED_HASH="$large_listed_hash" \
  RING_ONE="${ring_urls[0]}" RING_TWO="${ring_urls[1]}" \
  RING_THREE="${ring_urls[2]}" RING_FOUR="${ring_urls[3]}" \
  poly --script "$SCRIPT_DIR/ring.sml" > "$ring_dir/reference.log" 2>&1 || {
    cat "$ring_dir/reference.log" >&2
    exit 1
  }
require_grep 'cache ring passed' "$ring_dir/reference.log"
require_grep 'remote cache entry unusable for replica-timeout-contract: .*source cache blob missing:' "$ring_dir/reference.log"
