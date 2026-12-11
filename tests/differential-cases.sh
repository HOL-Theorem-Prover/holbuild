#!/usr/bin/env bash
# Compare the action and dependency keys emitted by every theory-bearing
# invocation in the CLI cases, including invocations that fail after planning.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=lib.sh
source "$root/tests/lib.sh"

if (( $# < 3 )); then
  echo "usage: tests/differential-cases.sh BASE_HOLBUILD NEW_HOLBUILD HOLDIR [CASE ...]" >&2
  exit 2
fi
base=$(realpath "$1")
new=$(realpath "$2")
holdir=$(realpath "$3")
shift 3

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp"' EXIT
base_root=$tmp/base-source
mkdir "$base_root"
git -C "$root" archive eaf9899285 | tar -xf - -C "$base_root"

# Some cases install or mutate a toolchain. Start with a private copy even
# when the source toolchain belongs to the machine's shared cache.
entry=$(dirname "$holdir")
entry_name=$(basename "$entry")
[[ -f "$entry/build.ok" ]] || {
  echo "HOLDIR must be a built holbuild toolchain cache entry" >&2
  exit 2
}
export HOLBUILD_TEST_GLOBAL_CACHE="$tmp/cache"
mkdir -p "$HOLBUILD_TEST_GLOBAL_CACHE/hol-toolchains"
cp -a --reflink=auto "$entry" "$HOLBUILD_TEST_GLOBAL_CACHE/hol-toolchains/$entry_name"
holdir="$HOLBUILD_TEST_GLOBAL_CACHE/hol-toolchains/$entry_name/$(basename "$holdir")"

unset HOLBUILD_CACHE HOLBUILD_DUMP_KEYS HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY
for name in $(compgen -e HOLBUILD_REMOTE_) $(compgen -e HOLBUILD_TEST_LIVE_REMOTE_); do
  unset "$name"
done
export HOLBUILD_PLAN_RECORD=check HOLBUILD_CHECKPOINT_EVERY_CONTEXT=1
export HOLBUILD_CHECK_SALVAGE=1 HOLBUILD_TEST_CGROUP=
export HOLBUILD_TEST_HOL_REV
HOLBUILD_TEST_HOL_REV=$(git -C "$holdir" rev-parse HEAD)

wrapper=$tmp/holbuild
cat > "$wrapper" <<'WRAPPER'
#!/usr/bin/env bash
set -euo pipefail
export HOLBUILD_DUMP_KEYS
result=$(mktemp "$HOLBUILD_CASE_KEYS/run.XXXXXX")
for arg; do
  if [[ $arg == action-spec ]]; then
    # Export writes a batch rather than a key dump. Retain the published
    # keys alongside ordinary build dumps, independently of spec digests.
    "$HOLBUILD_CASE_BINARY" "$@" | tee "$result.batch"
    exit
  fi
done
if [[ -z ${HOLBUILD_DUMP_KEYS:-} ]]; then
  if [[ $HOLBUILD_CASE_KEY_MODE == portable ]]; then
    export HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY=${HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY:-golden-toolchain-v1}
  fi
  if [[ -z ${HOLBUILD_CASE_STABLE_KEY:-} ]]; then
    HOLBUILD_DUMP_KEYS=$result
    exec "$HOLBUILD_CASE_BINARY" "$@"
  fi
  # Plan-record cases assert reuse. The SML planner fingerprints this path.
  HOLBUILD_DUMP_KEYS=$HOLBUILD_CASE_STABLE_KEY
  rm -f "$HOLBUILD_DUMP_KEYS"
fi
# Preserve dumps a fixture reads in its assertions and compare a copy.
status=0
"$HOLBUILD_CASE_BINARY" "$@" || status=$?
if [[ -f $HOLBUILD_DUMP_KEYS ]]; then
  cp -- "$HOLBUILD_DUMP_KEYS" "$result"
fi
exit "$status"
WRAPPER
chmod +x "$wrapper"

# Cases embed temporary paths in generated theories. Give equivalent
# fixture directories the same name while running the two sides in turn.
fixture_env="$tmp/case-env"
cat > "$fixture_env" <<'ENVIRONMENT'
mktemp() {
  if [[ $# == 2 && $1 == -d && $2 == "$TMPDIR/holbuild-test.XXXXXX" ]]; then
    local index=0
    until mkdir "$TMPDIR/holbuild-test.$index" 2>/dev/null; do
      [[ -d "$TMPDIR/holbuild-test.$index" ]] || return 1
      index=$((index + 1))
    done
    printf '%s/holbuild-test.%s\n' "$TMPDIR" "$index"
  else
    command mktemp "$@"
  fi
}
ENVIRONMENT

run_case() {
  local binary=$1 checkout=$2 case_name=$3 mode=$4 output=$5
  local fixtures="$tmp/fixtures"
  local runtime="$tmp/runtime"
  local cache="$tmp/case-cache"
  rm -rf "$fixtures" "$cache"
  mkdir -p "$output/keys" "$fixtures"
  case "$case_name" in
    # These cases use the default cache. Share the private toolchain bytes
    # across drivers so the exact dependency context key is comparable.
    check-orphaned-objects|gc) link_hol_toolchain_cache "$cache/holbuild" ;;
  esac
  ln -sfn "$checkout" "$runtime"
  local status=0
  (
    export HOLBUILD_ROOT="$runtime" TMPDIR="$fixtures" XDG_CACHE_HOME="$cache" BASH_ENV="$fixture_env"
    export HOLBUILD_CASE_KEYS="$output/keys" HOLBUILD_CASE_BINARY="$binary"
    case "$case_name" in
      check-run-loads|plan-record|plan-record-builds|shared-dependency-checkouts)
        export HOLBUILD_CASE_STABLE_KEY="$output/live.keys"
        ;;
    esac
    export REAL_HOLBUILD_BIN="$binary"
    export HOLBUILD_CASE_KEY_MODE="$mode"
    bash "$runtime/tests/cases/$case_name/test.sh" "$wrapper" "$holdir"
  ) > "$output/case.log" 2>&1 || status=$?
  printf '%s\n' "$status" > "$output/status"

  # Both drivers publish these keys with the real toolchain identity, even
  # when ordinary build dumps substitute a portable identity.
  if compgen -G "$output/keys/run.*.batch" >/dev/null; then
    awk '$1 == "action" && NF == 5 { print $5 "\t" $2 "\t" $3 }' \
      "$output"/keys/run.*.batch | LC_ALL=C sort > "$output/exports"
  else
    : > "$output/exports"
  fi
  # Preserve the multiset of theory-bearing plans. Cases can launch builds
  # concurrently, so a sequence numbered by wrapper launch order is unstable.
  local dump digest label
  for dump in "$output"/keys/run.*; do
    [[ $dump != *.batch && -s $dump ]] || continue
    label=$(awk -F '\t' 'NF == 3 {print $1; exit}' "$dump")
    [[ -n $label ]] || continue
    digest=$(sha256sum "$dump")
    printf '%s\t%s\n' "$label" "${digest%% *}"
  done | LC_ALL=C sort > "$output/plans"
}

compare_case() {
  local name=$1 mode=$2
  local output="$tmp/results/$name/$mode"
  local baseline=$base_root
  # Both drivers run the same warm catalogue and child heap scenarios.
  case "$name" in
    plan-record|max-heap) baseline=$root ;;
  esac
  run_case "$base" "$baseline" "$name" "$mode" "$output/base"
  case "$name" in
    driver-heap-floor)
      [[ $(cat "$output/base/status") == 0 && ! -s "$output/base/plans" && ! -s "$output/base/exports" ]] || return 1
      printf '%s has no action plans (SML driver heap assertions retired)\n' "$name"
      return 0
      ;;
    action-sandbox-trust|checkpoint-store-lease|child-observation|export-file-hash|large-artifact-restore|remove-tree)
      if [[ ! -s "$output/base/plans" && ! -s "$output/base/exports" ]]; then
        [[ $(cat "$output/base/status") == 0 ]] || return 1
        printf '%s has no action plans (ported to Rust workspace tests)\n' "$name"
        return 0
      fi
      ;;
  esac
  # The old process case exercised the supervisor directly. Its replacement
  # also plans a real build, so run that fixture against the base binary too.
  if [[ $name == process-group-cancellation && ! -s "$output/base/plans" ]]; then
    [[ $(cat "$output/base/status") == 0 ]] || return 1
    run_case "$base" "$root" "$name" "$mode" "$output/replacement-base"
    mv "$output/base" "$output/original-base"
    mv "$output/replacement-base" "$output/base"
  fi
  run_case "$new" "$root" "$name" "$mode" "$output/new"
  if [[ $name == analyser-failure && ! -s "$output/base/plans" ]]; then
    # The base case calls the SML driver internals directly. The Rust case
    # exercises the analyser through the CLI, including its raw wait status.
    for side in base new; do
      if [[ $(cat "$output/$side/status") != 0 ]]; then
        tail -n 25 "$output/$side/case.log" >&2
        return 1
      fi
    done
    printf '%s %s checked on both drivers (no base action plans)\n' "$name" "$mode"
    return 0
  fi
  local differences=0
  if ! diff -u "$output/base/plans" "$output/new/plans"; then
    differences=1
  fi
  if ! diff -u "$output/base/exports" "$output/new/exports"; then
    differences=1
  fi
  for side in base new; do
    if [[ $(cat "$output/$side/status") != 0 ]]; then
      printf '%s %s case failed on %s\n' "$name" "$mode" "$side" >&2
      tail -n 25 "$output/$side/case.log" >&2
      differences=1
    fi
  done
  if (( differences == 0 )) && [[ -s "$output/base/plans" ]]; then
    printf 'ok %s %s (%s plans)\n' "$name" "$mode" "$(wc -l < "$output/base/plans")"
  fi
  return "$differences"
}

failed=0
if (( $# == 0 )); then
  for test_script in "$base_root"/tests/cases/*/test.sh; do
    set -- "$@" "$(basename "$(dirname "$test_script")")"
  done
fi
for name in "$@"; do
  [[ $name != */* && -f "$base_root/tests/cases/$name/test.sh" ]] || {
    echo "unknown case: $name" >&2
    exit 2
  }
  for mode in portable real; do
    compare_case "$name" "$mode" || failed=1
  done
done
exit "$failed"
