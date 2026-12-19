#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" failed-prefix-resume-overflow

# Repeating TRY over many goals records thousands of leaves and events.
# Serializing cumulative history per leaf used hundreds of MB of sidecar
# metadata and much more heap on resume, before any tactic timeout applied.
write_script() {
  cat > "$project/src/AScript.sml" <<SML
Theory A

val many_tac = HolbuildTacticCompat.lift_tactic (fn g =>
  (List.tabulate (1000, fn _ => g), fn ths => hd ths));

Theorem many_leaves:
  T
Proof
  many_tac >> TRY ALL_TAC >> TRY ALL_TAC >> TRY ALL_TAC >>
  TRY ALL_TAC >> TRY ALL_TAC >> TRY ALL_TAC >>
  $1
QED
SML
}

build() {
  (cd "$project" && timeout 120 "$HOLBUILD_BIN" build --tactic-timeout 2.5 "$@" ATheory)
}

write_script 'FAIL_TAC "seed suffix failure"'
seed_log=$tmpdir/seed.log
if build >"$seed_log" 2>&1; then
  echo "expected seed build to fail" >&2
  exit 1
fi
require_grep "seed suffix failure" "$seed_log"
checkpoint=$(find "$project/.holbuild/checkpoints" -name 'many_leaves_failed_prefix.save' -print -quit)
require_file "$checkpoint.meta"
require_grep '^step_count=6001$' "$checkpoint.meta"
if (($(wc -c <"$checkpoint.meta") > 4096)); then
  echo "large proof checkpoint metadata did not stay compact" >&2
  exit 1
fi

write_script 'ACCEPT_TAC TRUTH'
resume_log=$tmpdir/resume.log
if ! build >"$resume_log" 2>&1; then
  cat "$resume_log" >&2
  exit 1
fi
require_grep "from: failed-prefix checkpoint in many_leaves" "$resume_log"
build_log=$project/.holbuild/logs/current/failed-prefix-resume-overflow/ATheory/build.log
require_grep 'holreplayedn=1[[:space:]]' "$build_log"

# The same proof and tactic budget must succeed without its saved prefix.
build --force=theory --skip-checkpoints >"$tmpdir/fresh.log" 2>&1
