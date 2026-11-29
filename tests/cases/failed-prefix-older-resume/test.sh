#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# A check that resumes from an older failed prefix that is still valid, one
# saved before a later check moved it forward, only reruns more steps: it
# reaches the verdict and the diagnostics a resume from the newest prefix
# reaches.

tmpdir=$(make_temp_dir)
cleanup() { cleanup_temp_dir "$tmpdir"; }
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
counter=$tmpdir/step-count.txt
mkdir -p "$project/src"
touch "$counter"
cat > "$project/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "failed-prefix-older-resume"

[build]
members = ["src"]
TOML

# counted_tac counts the times it runs, so a resume shows which steps it reran.
cat > "$project/src/AScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";
fun counted_tac g =
  let val out = TextIO.openAppend "$counter"
  in TextIO.output(out, "x"); TextIO.closeOut out; ALL_TAC g end;
Theorem before_older:
  T
Proof
  ACCEPT_TAC TRUTH
QED
Theorem older:
  (1 = 1 /\\ 2 = 2) /\\ 3 = 3
Proof
  CONJ_TAC
  >- (CONJ_TAC
      >- (counted_tac >> ACCEPT_TAC (REFL \`\`1\`\`))
      >- (counted_tac >> FAIL_TAC "seed failure"))
  >- (counted_tac >> counted_tac >> FAIL_TAC "newest failure")
QED
val _ = export_theory();
SML

edit() {
  python3 - "$project/src/AScript.sml" "$1" "$2" <<'PY'
import sys
from pathlib import Path
path = Path(sys.argv[1])
text = path.read_text()
assert text.count(sys.argv[2]) == 1, sys.argv[2]
path.write_text(text.replace(sys.argv[2], sys.argv[3]))
PY
}

count() { wc -c < "$counter" | tr -d ' '; }

build() {
  local log=$1
  if (cd "$project" && "$HOLBUILD_BIN" build ATheory) >"$log" 2>&1; then echo pass; else echo fail; fi
}

prefix_files() { echo "$checkpoint" "$checkpoint.ok" "$checkpoint.meta" "$checkpoint.prefix"; }

step_count() { sed -n 's/^step_count=//p' "$checkpoint.meta"; }

# The seed saves the older prefix: it stops in the inner CONJ_TAC branch.
[[ "$(build "$tmpdir/seed.log")" = fail ]] || { cat "$tmpdir/seed.log" >&2; echo "seed passed" >&2; exit 1; }
require_grep "seed failure" "$tmpdir/seed.log"
checkpoint=$(find "$project/.holbuild/checkpoints" -name 'older_failed_prefix.save' -print -quit)
require_file "$checkpoint"
older_steps=$(step_count)
mkdir "$tmpdir/older"
# shellcheck disable=SC2046
cp -p $(prefix_files) "$tmpdir/older/"

# The next check gets past it and moves the prefix forward to the last
# branch: the newest prefix.
edit 'FAIL_TAC "seed failure"' 'ACCEPT_TAC (REFL ``2``)'
[[ "$(build "$tmpdir/newest.log")" = fail ]] || { cat "$tmpdir/newest.log" >&2; echo "newest passed" >&2; exit 1; }
require_grep "newest failure" "$tmpdir/newest.log"
require_grep "restoring proof-ir prefix with $older_steps successful leaf steps" "$tmpdir/newest.log"
newest_steps=$(step_count)
(( newest_steps > older_steps )) || { echo "the prefix did not move forward: $newest_steps steps" >&2; exit 1; }

# Every later check starts from this state, the build tree and cache alike.
cp -a "$project/.holbuild" "$tmpdir/state-holbuild"
cp -a "$tmpdir/cache" "$tmpdir/state-cache"
reset_state() {
  rm -rf "$project/.holbuild" "$tmpdir/cache"
  cp -a "$tmpdir/state-holbuild" "$project/.holbuild"
  cp -a "$tmpdir/state-cache" "$tmpdir/cache"
}
use_older() {
  local f
  for f in $(prefix_files); do cp -p "$tmpdir/older/$(basename "$f")" "$f"; done
}

# The diagnostics of a check: its console output and theory build log
# without the lines that say where it resumed, when it ran and how long it
# took, and the theory files it exported, if any.
diagnostics() {
  local log=$1
  cat "$log" "$project/.holbuild/logs/current/failed-prefix-older-resume/ATheory/build.log" |
    grep -v -E '^resuming |^  from: |restoring proof-ir prefix|^holbuild hol-phases |^holbuild finished in |^Theory "A" took '
  (cd "$project/.holbuild" &&
     find . \( -path ./logs -o -path ./checkpoints \) -prune -o -type f -name 'ATheory.*' -print |
     sort | xargs -r sha256sum)
}

# One check of the current source, from the newest prefix and then from the
# older one: same verdict and diagnostics, and the older reruns more steps.
compare() {
  local name=$1 want=$2
  local before newest_ran older_ran verdict_newest verdict_older
  reset_state
  before=$(count)
  verdict_newest=$(build "$tmpdir/$name-from-newest.log")
  newest_ran=$(( $(count) - before ))
  diagnostics "$tmpdir/$name-from-newest.log" > "$tmpdir/$name-from-newest.diag"
  require_grep "restoring proof-ir prefix with $newest_steps successful leaf steps" "$tmpdir/$name-from-newest.log"

  reset_state
  use_older
  before=$(count)
  verdict_older=$(build "$tmpdir/$name-from-older.log")
  older_ran=$(( $(count) - before ))
  diagnostics "$tmpdir/$name-from-older.log" > "$tmpdir/$name-from-older.diag"
  require_grep "restoring proof-ir prefix with $older_steps successful leaf steps" "$tmpdir/$name-from-older.log"

  for log in "$tmpdir/$name-from-newest.log" "$tmpdir/$name-from-older.log"; do
    if grep -q "discarding" "$log"; then cat "$log" >&2; echo "$name: a resume discarded its prefix" >&2; exit 1; fi
  done
  [[ "$verdict_newest" = "$want" ]] || { cat "$tmpdir/$name-from-newest.log" >&2; echo "$name: expected $want from the newest prefix" >&2; exit 1; }
  [[ "$verdict_older" = "$verdict_newest" ]] || {
    cat "$tmpdir/$name-from-older.log" >&2
    echo "$name: the older prefix gave $verdict_older, the newest $verdict_newest" >&2
    exit 1
  }
  diff -u "$tmpdir/$name-from-newest.diag" "$tmpdir/$name-from-older.diag" >&2 || {
    echo "$name: the older prefix gave other diagnostics" >&2
    exit 1
  }
  (( older_ran > newest_ran )) || {
    echo "$name: the older prefix reran $older_ran steps, the newest $newest_ran" >&2
    exit 1
  }
  echo "$name: verdict $verdict_newest; steps rerun from the newest prefix $newest_ran, from the older $older_ran"
}

# A check that fails later than either prefix.
edit 'FAIL_TAC "newest failure"' 'counted_tac >> FAIL_TAC "later failure"'
compare later fail
require_grep "later failure" "$tmpdir/later-from-older.log"

# A check whose proof now finishes: the theory it exports is the same too.
edit 'counted_tac >> FAIL_TAC "later failure"' 'ACCEPT_TAC (REFL ``3``)'
compare passing pass
require_grep "ATheory built" "$tmpdir/passing-from-older.log"
