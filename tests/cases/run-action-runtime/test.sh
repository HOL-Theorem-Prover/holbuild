#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/toolchain.sh
source "$SCRIPT_DIR/../../lib/toolchain.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

tmpdir=$(make_temp_dir)
server_pid=""
cleanup() {
  cleanup_pids TERM "$server_pid"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT
use_case_cache "$tmpdir/cache"
original_cache=$HOLBUILD_CACHE
alternate_cache=$tmpdir/alternate-cache
project=$tmpdir/project
write_simple_project "$project" native

unset HOLDIR HOLBUILD_HOLDIR
original_hol=$(cd "$project" && "$HOLBUILD_BIN" buildhol | tail -n 1)
original_entry=${original_hol%/hol}
key=${original_entry##*/}

# Model a cache that points at a separate installation. Own the target so
# even a regression in the copy cannot overwrite a shared base state.
copy_test_toolchain "$original_entry" "$tmpdir/installation"
linked_entry=$tmpdir/linked-cache/hol-toolchains/$key
mkdir -p "$linked_entry"
ln -s "$tmpdir/installation/"* "$linked_entry/"
linked_state=$tmpdir/installation/hol/bin/hol.state
state_stamp=$(stat -c '%d %i %y' "$linked_state")
state_hash=$(sha256sum "$linked_state")

alternate_entry=$alternate_cache/hol-toolchains/$key
alternate=$alternate_entry/hol
copy_test_toolchain "$linked_entry" "$alternate_entry"
cp -aL "$original_entry/analysers" "$alternate_entry/"
link_hol_toolchain_cache "$alternate_cache"
cat > "$tmpdir/export-state.sml" <<SML
val _ = PolyML.SaveState.saveState "$tmpdir/alternate.state";
SML
(cd "$tmpdir" && "$original_hol/bin/hol" run --noconfig "$tmpdir/export-state.sml")
mv "$tmpdir/alternate.state" "$alternate/bin/hol.state"
if [[ $(stat -c '%d %i %y' "$linked_state") != "$state_stamp" ||
      $(sha256sum "$linked_state") != "$state_hash" ]]; then
  echo "replacing the fixture state changed the linked installation" >&2
  exit 1
fi
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$tmpdir/control"

client() {
  local cache=$1
  shift
  (cd "$project" && HOLBUILD_CACHE=$cache "$HOLBUILD_BIN" --remote-cache "$remote_url" "$@")
}
for cache in original alternate; do
  cache_var=${cache}_cache
  client "${!cache_var}" plan --json > "$tmpdir/$cache.json"
done
read -r original_exact alternate_exact < <(python3 - "$tmpdir" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
original, alternate = [
    json.loads((root / f"{name}.json").read_bytes())["toolchain"] for name in ("original", "alternate")
]
assert original["rev"] == alternate["rev"]
assert original["theory_key"] == alternate["theory_key"]
assert original["exact_key"] != alternate["exact_key"]
print(original["exact_key"], alternate["exact_key"])
PY
)

cat > "$tmpdir/produce.sml" <<'SML'
structure RuntimeFixture = struct val result = "module loaded" end;
val (base_id, _) = List.last (PolyML.SaveState.showHierarchyWithIds ());
val output = OS.Path.concat (valOf (OS.Process.getEnv "HOLBUILD_RUN_OUTPUT_DIR"), "module");
val _ = PolyML.SaveState.saveDependentModule
  (output, {sigs = [], structs = ["RuntimeFixture"], functors = [], onStartup = NONE}, [(base_id, "")]);
SML
producer=(--script "$tmpdir/produce.sml" --output module hol:bool)
client "$original_cache" run-action --export-only --toolchain-exact "$original_exact" "${producer[@]}" > "$tmpdir/original.plan"
read -r original_context original_key original_spec < "$tmpdir/original.plan"
[[ $original_context == HOL:boolTheory ]]

mkdir "$tmpdir/worker"
# Model differing semantic keys during native runtime rollout. The cached
# HOL checkout and the actual alternative base state remain the same.
semantic=$alternate_entry/theory-toolchain
cp "$semantic" "$tmpdir/alternate-semantic"
sed "s/^key=.*/key=$(printf '%064d' 0)/" "$tmpdir/alternate-semantic" > "$semantic"
run_exec_action_worker wrong-runtime "$alternate_cache" "$original_spec" "$tmpdir/worker"
expect_exec_action wrong-runtime 4 "status=failed" "failure=spec-rejected"
require_grep "run requires exact HOL toolchain $original_exact, worker has $alternate_exact" "$tmpdir/wrong-runtime.result"
cp "$tmpdir/alternate-semantic" "$semantic"
client "$original_cache" run-action --fetch-only --outputs-dir "$tmpdir/rejected" \
  --toolchain-exact "$original_exact" "${producer[@]}" > "$tmpdir/rejected.fetch"
require_grep "^HOL:boolTheory $original_key missing$" "$tmpdir/rejected.fetch"

produce() {
  local label=$1 cache=$2 exact=$3 key=$4 spec=$5
  run_exec_action_worker "$label" "$cache" "$spec" "$tmpdir/worker"
  expect_exec_action "$label" 0 "status=built"
  for dest in "$label" "$label-repeat"; do
    client "$cache" run-action --remote-exec http://127.0.0.1:1 --outputs-dir "$tmpdir/$dest" \
      --toolchain-exact "$exact" "${producer[@]}" > "$tmpdir/$dest.fetch"
    require_grep "^HOL:boolTheory $key cached$" "$tmpdir/$dest.fetch"
  done
  cmp "$tmpdir/$label/HOL/boolTheory/module" "$tmpdir/$label-repeat/HOL/boolTheory/module"
}
load_module() {
  local module=$1 hol=$2
  cat > "$tmpdir/load.sml" <<SML
val _ = PolyML.SaveState.loadModule "$module";
val _ = print (RuntimeFixture.result ^ "\\n");
SML
  (cd "$tmpdir" && "$hol/bin/hol" run --noconfig --holstate "$hol/bin/hol.state" "$tmpdir/load.sml")
}

produce original "$original_cache" "$original_exact" "$original_key" "$original_spec"
original_module=$tmpdir/original/HOL/boolTheory/module
load_module "$original_module" "$original_hol" > "$tmpdir/load-original.log" 2>&1
require_grep '^module loaded$' "$tmpdir/load-original.log"
if load_module "$original_module" "$alternate" > "$tmpdir/load-incompatible.log" 2>&1; then
  echo "the newly exported base state loaded the original runtime's module" >&2
  exit 1
fi
require_grep 'Required memory space is not present' "$tmpdir/load-incompatible.log"

client "$alternate_cache" run-action --export-only --toolchain-exact "$alternate_exact" "${producer[@]}" > "$tmpdir/alternate.plan"
read -r alternate_context alternate_key alternate_spec < "$tmpdir/alternate.plan"
[[ $alternate_context == HOL:boolTheory && $alternate_key != "$original_key" ]]
produce alternate "$alternate_cache" "$alternate_exact" "$alternate_key" "$alternate_spec"
load_module "$tmpdir/alternate/HOL/boolTheory/module" "$alternate" > "$tmpdir/load-alternate.log" 2>&1
require_grep '^module loaded$' "$tmpdir/load-alternate.log"
