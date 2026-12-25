#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmp=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmp" "$?"' EXIT
use_case_cache "$tmp/cache"
unset HOLBUILD_NO_GENERATORS

mkdir "$tmp/project"
cd "$tmp/project"
write_simple_project "$PWD" no-generators
mkdir data
cat >> holproject.toml <<'TOML'

[[generate]]
name = "make-g"
command = ["sh", "-c", "echo ran >> data/runs; cp data/g.txt src/GScript.sml"]
inputs = ["data/g.txt"]
outputs = ["src/GScript.sml"]
TOML
write_action_theorem "$PWD" G bool g_thm 'ACCEPT_TAC TRUTH'
mv src/GScript.sml data/g.txt
write_action_theorem "$PWD" Early bool early_thm 'ACCEPT_TAC TRUTH'
write_action_theorem "$PWD" Child "Early G" child_thm 'ACCEPT_TAC TRUTH'
printf 'val _ = print "ran";\n' > run.sml

runs() { if [[ -e data/runs ]]; then wc -l < data/runs | tr -d ' '; else echo 0; fi; }

# refused REASON COMMAND...: exits 4 with REASON and runs no generator.
refused() {
  local reason=$1 before rc=0
  shift
  before=$(runs)
  HOLBUILD_NO_GENERATORS=1 "$HOLBUILD_BIN" "$@" > "$tmp/out" 2> "$tmp/err" || rc=$?
  cat "$tmp/out" "$tmp/err" > "$tmp/refused"
  [[ $rc == 4 ]] || { echo "$* exited $rc, not 4" >&2; cat "$tmp/refused" >&2; exit 1; }
  require_grep "generator make-g of package no-generators can't run here" "$tmp/refused"
  require_grep "$reason" "$tmp/refused"
  [[ $(runs) == "$before" ]] || { echo "$* ran the generator" >&2; exit 1; }
}

every_command_refused() {
  local reason=$1 key=$2
  refused "$reason" build --dry-run GTheory
  refused "$reason" build GTheory
  refused "$reason" plan --json GTheory
  local json
  for json in "--json build" "check --json"; do
    # shellcheck disable=SC2086
    refused "$reason" $json GTheory
    require_grep '"event":"error"' "$tmp/out"
    [[ ! -s $tmp/err ]]
  done
  refused "$reason" run-theory --cache-dir "$HOLBUILD_CACHE" --target GTheory --input-key "$key" --event-fd 1
  require_grep '"kind":"rejected"' "$tmp/refused"
  refused "$reason" run-script --cache-dir "$HOLBUILD_CACHE" --context GTheory --script run.sml --streams --event-fd 1
}

# refused_late REASON CHANGE FILE REPLY COMMAND...: as refused, but CHANGE comes when the run
# has written FILE and waits for REPLY, whose KEY is the one the run asked about.
refused_late() {
  local reason=$1 change=$2 file=$3 reply=$4 job
  rm -f "$file" "$tmp/out"
  cp data/g.txt "$tmp/g.txt"
  mkfifo "$tmp/control"
  (refused "$reason" "${@:5}" --event-fd 1 --control-fd 0 < "$tmp/control") &
  job=$!
  exec 3> "$tmp/control"
  until [[ -s $file ]]; do
    kill -0 "$job" || exit 1
    sleep 0.05
  done
  eval "$change"
  printf '%s\n' "${reply/KEY/$(sed -n 's/.*"key":"\([^"]*\)".*/\1/p' "$tmp/out")}" >&3
  exec 3>&-
  wait "$job"
  rm "$tmp/control"
  cp "$tmp/g.txt" data/g.txt
}

stale="missing or out of date"
every_command_refused "$stale" "$(printf '%064d' 0)"
HOLBUILD_NO_GENERATORS=1 "$HOLBUILD_BIN" build EarlyTheory > "$tmp/early"

# The hint's command makes the outputs, and the switch then lets them pass.
"$HOLBUILD_BIN" build --dry-run --remote-only GTheory > "$tmp/hint"
[[ $(runs) == 1 ]]
HOLBUILD_NO_GENERATORS=1 "$HOLBUILD_BIN" build GTheory > "$tmp/built"
HOLBUILD_NO_GENERATORS=1 "$HOLBUILD_BIN" plan --json GTheory > "$tmp/plan.json"
HOLBUILD_NO_GENERATORS=1 "$HOLBUILD_BIN" build --dry-run GTheory > "$tmp/plan"
HOLBUILD_NO_GENERATORS=1 "$HOLBUILD_BIN" check --json GTheory > "$tmp/check.json"
[[ $(runs) == 1 ]]
key=$(plan_input_key "$tmp/plan" GTheory)

# A run checks a generator again after planning.
"$HOLBUILD_BIN" build --dry-run ChildTheory > "$tmp/plan"
child=$(plan_input_key "$tmp/plan" ChildTheory)
late() {
  refused_late "$1" "$2" "$tmp/out" '{"type":"run_ready","key":"KEY","found":false}' \
    run-script --cache-dir "$HOLBUILD_CACHE" --context GTheory --script run.sml --streams
  require_grep '"status":"failed"' "$tmp/out"
  refused_late "$1" "$2" .holbuild/obj/src/EarlyTheory.dat "{\"type\":\"parent_final\",\"input_key\":\"$key\"}" \
    run-theory --cache-dir "$HOLBUILD_CACHE" --target ChildTheory --input-key "$child" \
    --force=theory --late-parent GTheory
  require_grep '"kind":"rejected"' "$tmp/out"
}
late "$stale" "echo >> data/g.txt"
late "input not found" "rm data/g.txt"

printf '\n' >> data/g.txt
every_command_refused "$stale" "$key"
mv data/g.txt data/away
every_command_refused "input not found" "$key"
mv data/away data/g.txt

HOLBUILD_NO_GENERATORS=0 "$HOLBUILD_BIN" build GTheory > "$tmp/again"
[[ $(runs) == 2 ]]
