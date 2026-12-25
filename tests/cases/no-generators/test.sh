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

# passes_late CHANGE FIRST PATTERN FILE REPLY COMMAND...: COMMAND, sent FIRST, passes though
# CHANGE comes when FILE has PATTERN and it waits for REPLY, whose KEY is the one it asked about.
passes_late() {
  local change=$1 first=$2 pattern=$3 file=$4 reply=$5 job
  rm -f "$tmp/out" .holbuild/obj/src/EarlyTheory.dat
  cp data/g.txt "$tmp/g.txt"
  mkfifo "$tmp/control"
  HOLBUILD_NO_GENERATORS=1 "$HOLBUILD_BIN" "${@:6}" --event-fd 1 --control-fd 0 \
    < "$tmp/control" > "$tmp/out" 2> "$tmp/err" &
  job=$!
  exec 3> "$tmp/control"
  printf '%s' "$first" >&3
  until grep -qs "$pattern" "$file"; do
    kill -0 "$job" 2>/dev/null || { echo "$6 ended early" >&2; cat "$tmp/out" "$tmp/err" >&2; exit 1; }
    sleep 0.05
  done
  eval "$change"
  printf '%s\n' "${reply/KEY/$(sed -n 's/.*"key":"\([^"]*\)".*/\1/p' "$tmp/out")}" >&3
  exec 3>&-
  wait "$job" || { echo "$6 failed after '$change'" >&2; cat "$tmp/out" "$tmp/err" >&2; exit 1; }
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

# A run settles each generator once: a later change of its input doesn't stop it.
"$HOLBUILD_BIN" build --dry-run ChildTheory > "$tmp/plan"
child=$(plan_input_key "$tmp/plan" ChildTheory)
rm "$HOLBUILD_CACHE/actions/$key/manifest"
"$HOLBUILD_BIN" run-theory --cache-dir "$HOLBUILD_CACHE" --target GTheory --input-key "$key" \
  --skip-checkpoints --event-fd 1 --control-fd 0 < /dev/null > "$tmp/out"
outline=$(sed -n 's/.*"outline_key":"\([^"]*\)".*/\1/p' "$tmp/out")
final="{\"type\":\"parent_final\",\"input_key\":\"$key\"}"
for change in "echo >> data/g.txt" "rm data/g.txt"; do
  passes_late "$change" "" '"key"' "$tmp/out" '{"type":"run_ready","key":"KEY","found":false}' \
    run-script --cache-dir "$HOLBUILD_CACHE" --context GTheory --script run.sml --streams
  passes_late "$change" "" early_thm .holbuild/obj/src/EarlyTheory.dat "$final" \
    run-theory --cache-dir "$HOLBUILD_CACHE" --target ChildTheory --input-key "$child" \
    --force=theory --late-parent GTheory
  rm "$HOLBUILD_CACHE/actions/$child/manifest"
  passes_late "$change" "{\"type\":\"parent_outline\",\"input_key\":\"$key\",\"outline_key\":\"$outline\"}"$'\n' \
    deps_loaded "$tmp/out" "$final" \
    run-theory --cache-dir "$HOLBUILD_CACHE" --target ChildTheory --input-key "$child" \
    --skip-checkpoints --late-parent GTheory
done
[[ $(runs) == 1 ]]

printf '\n' >> data/g.txt
every_command_refused "$stale" "$key"
mv data/g.txt data/away
every_command_refused "input not found" "$key"
mv data/away data/g.txt

HOLBUILD_NO_GENERATORS=0 "$HOLBUILD_BIN" build GTheory > "$tmp/again"
[[ $(runs) == 2 ]]

# The same for a build whose first theory edits the input of the others.
cat >> holproject.toml <<'TOML'

[[generate]]
name = "make-h"
command = ["sh", "-c", "cp data/h.txt src/HScript.sml; sed 1s/H/I/ data/h.txt > src/IScript.sml"]
inputs = ["data/h.txt"]
outputs = ["src/HScript.sml", "src/IScript.sml"]
TOML
write_action_theorem "$PWD" H Edits h_thm 'ACCEPT_TAC TRUTH'
mv src/HScript.sml data/h.txt
write_action_theorem "$PWD" Edits bool edits_thm 'ACCEPT_TAC TRUTH'
printf 'val _ = OS.Process.system "echo >> %s/data/h.txt";\n' "$PWD" >> src/EditsScript.sml
"$HOLBUILD_BIN" build --dry-run HTheory ITheory > "$tmp/plan"
HOLBUILD_NO_GENERATORS=1 "$HOLBUILD_BIN" --json build HTheory ITheory > "$tmp/edited"
! cmp -s data/h.txt src/HScript.sml
